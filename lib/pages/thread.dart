import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:auto_size_text/auto_size_text.dart';
import 'package:chan/main.dart';
import 'package:chan/models/attachment.dart';
import 'package:chan/models/board.dart';
import 'package:chan/models/thread.dart';
import 'package:chan/pages/master_detail.dart';
import 'package:chan/pages/overscroll_modal.dart';
import 'package:chan/pages/posts.dart';
import 'package:chan/pages/attachments.dart';
import 'package:chan/pages/thread_watch_controls.dart';
import 'package:chan/services/apple.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/filtering.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/notifications.dart';
import 'package:chan/services/outbox.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/pick_archive.dart';
import 'package:chan/services/posts_image.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/share.dart';
import 'package:chan/services/theme.dart';
import 'package:chan/services/thread_watcher.dart';
import 'package:chan/services/translation.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/pages/gallery.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/adaptive.dart';
import 'package:chan/widgets/attachment_thumbnail.dart';
import 'package:chan/widgets/attachment_viewer.dart';
import 'package:chan/widgets/default_gesture_detector.dart';
import 'package:chan/widgets/imageboard_icon.dart';
import 'package:chan/widgets/imageboard_scope.dart';
import 'package:chan/widgets/notifying_icon.dart';
import 'package:chan/widgets/poll.dart';
import 'package:chan/widgets/post_row.dart';
import 'package:chan/widgets/post_spans.dart';
import 'package:chan/widgets/refreshable_list.dart';
import 'package:chan/widgets/reply_box.dart';
import 'package:chan/widgets/scroll_tracker.dart';
import 'package:chan/widgets/segmented.dart';
import 'package:chan/widgets/shareable_posts.dart';
import 'package:chan/widgets/thread_spans.dart';
import 'package:chan/widgets/timed_rebuilder.dart';
import 'package:chan/widgets/util.dart';
import 'package:chan/widgets/weak_gesture_recognizer.dart';
import 'package:chan/widgets/weak_navigator.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:chan/models/post.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:mutex/mutex.dart';
import 'package:provider/provider.dart';

class OpenGalleryIntent extends Intent {
	const OpenGalleryIntent();
}

class _PersistentThreadStateSnapshot {
	final Thread? thread;
	final int hiddenPostIdsLength;
	final int postsMarkedAsYouLength;
	final DateTime? savedTime;
	final int receiptsLength;
	final int markedReceiptsLength;
	final int treeHiddenIdsLength;
	final int hiddenPosterIdsLength;
	final bool? useTree;
	final PostSortingMethod? postSortingMethod;
	final int overrideShowPostIdsLength;
	final bool? showInHistory;

	_PersistentThreadStateSnapshot.empty() :
		thread = null,
		hiddenPostIdsLength = 0,
		postsMarkedAsYouLength = 0,
		savedTime = null,
		receiptsLength = 0,
		markedReceiptsLength = 0,
		treeHiddenIdsLength = 0,
		hiddenPosterIdsLength = 0,
		useTree = null,
		postSortingMethod = PostSortingMethod.none,
		overrideShowPostIdsLength = 0,
		showInHistory = true;

	_PersistentThreadStateSnapshot.of(PersistentThreadState s) :
		thread = s.thread,
		hiddenPostIdsLength = s.hiddenPostIds.length,
		postsMarkedAsYouLength = s.postsMarkedAsYou.length,
		savedTime = s.savedTime,
		receiptsLength = s.receipts.length,
		markedReceiptsLength = s.receipts.where((receipt) => receipt.markAsYou).length,
		treeHiddenIdsLength = s.treeHiddenPostIds.length,
		hiddenPosterIdsLength = s.hiddenPosterIds.length,
		useTree = s.useTree,
		postSortingMethod = s.postSortingMethod,
		overrideShowPostIdsLength = s.overrideShowPostIds.length,
		showInHistory = s.showInHistory;
	
	@override
	bool operator == (Object o) =>
		identical(this, o) ||
		(o is _PersistentThreadStateSnapshot) &&
		(o.thread == thread) &&
		(o.hiddenPostIdsLength == hiddenPostIdsLength) &&
		(o.postsMarkedAsYouLength == postsMarkedAsYouLength) &&
		(o.savedTime == savedTime) &&
		(o.receiptsLength == receiptsLength) &&
		(o.markedReceiptsLength == markedReceiptsLength) &&
		(o.treeHiddenIdsLength == treeHiddenIdsLength) &&
		(o.hiddenPosterIdsLength == hiddenPosterIdsLength) &&
		(o.useTree == useTree) &&
		(o.postSortingMethod == postSortingMethod) &&
		(o.overrideShowPostIdsLength == overrideShowPostIdsLength) &&
		(o.showInHistory == showInHistory);
	
	@override
	int get hashCode => thread?.identifier.hashCode ?? 0;
}

extension _DisableUpdates on PersistentThreadState {
	bool get disableUpdates => (thread?.isDeleted ?? false) || (thread?.isArchived ?? false) || (thread?.isLocked ?? false);
}

enum _AttachmentCachingStatus {
	uncached,
	cached,
	willNotAutoCache,
	uncacheable;
	bool get isCached => this == cached;
}

class ThreadPage extends StatefulWidget {
	final ThreadIdentifier thread;
	final int? initialPostId;
	final String? initiallyForceArchive;
	final String? initiallyHintArchive;
	final int boardSemanticId;
	final String? initialSearch;
	final ValueChanged<ThreadIdentifier>? onWantChangeThread;

	const ThreadPage({
		required this.thread,
		this.initialPostId,
		this.initiallyForceArchive,
		this.initiallyHintArchive,
		required this.boardSemanticId,
		this.initialSearch,
		this.onWantChangeThread,
		Key? key
	}) : super(key: key);

	@override
	createState() => ThreadPageState();
}

class ThreadPageState extends State<ThreadPage> {
	late PersistentThreadState persistentState;
	final _shareButtonKey = GlobalKey(debugLabel: '_ThreadPageState._shareButtonKey');
	final _weakNavigatorKey = GlobalKey<WeakNavigatorState>(debugLabel: '_ThreadPageState._weakNavigatorKey');
	final _replyBoxKey = GlobalKey<ReplyBoxState>(debugLabel: '_ThreadPageState._replyBoxKey');
	final _listKey = GlobalKey<RefreshableListState>(debugLabel: '_ThreadPageState._listKey');

	bool _useAllDummies = false;
	late final RefreshableListController<Post> _listController;
	late PostSpanRootZoneData zone;
	bool _blocked = false;
	bool _pendingUpdateHapticFeedback = false;
	bool get blocked => _blocked;
	set blocked(bool value) {
		_blocked = value;
		if (!value && _pendingUpdateHapticFeedback) {
			WidgetsBinding.instance.addPostFrameCallback((_) {
				if (mounted && !blocked && _pendingUpdateHapticFeedback) {
					_pendingUpdateHapticFeedback = false;
					mediumHapticFeedback();
				}
			});
		}
	}

	void _onUpdateHapticFeedback() {
		if (blocked) {
			_pendingUpdateHapticFeedback = true;
		}
		else {
			mediumHapticFeedback();
		}
	}
	Listenable? _threadStateListenable;
	int lastSavedPostsLength = 0;
	int lastHiddenMD5sLength = 0;
	_PersistentThreadStateSnapshot _lastPersistentThreadStateSnapshot = _PersistentThreadStateSnapshot.empty();
	bool _foreground = false;
	RequestPriority get _priority => _foreground ? RequestPriority.interactive : RequestPriority.functional;
	PersistentBrowserTab? _parentTab;
	final List<VoidCallback> _postUpdateCallbacks = [];
	final Map<int, double> _highlightPosts = {};
	bool _searching = false;
	bool _passedFirstLoad = false;
	int? _firstSeenIndex;
	int? _lastSeenIndex;
	bool _showingWatchMenu = false;
	final Map<Attachment, _AttachmentCachingStatus> _cached = {};
	final List<Attachment> _cachingQueue = [];
	final _indicatorKey = GlobalKey<_ThreadPositionIndicatorState>();
	(ThreadIdentifier, String)? _suggestedNewGeneral;
	ThreadIdentifier? _rejectedNewGeneralSuggestion;
	late final EasyListenable _glowingPostsAnimation;
	int? _glowingPostId;
	final _scrollLock = Mutex();
	final _threadStateListenableUpdateMutex = Mutex();
	late final StreamSubscription<(Attachment, Object)> _cacheSubscription;
	(Object, StackTrace)? _ensureAllTranslatedError;
	final Set<int> _hotPostIds = {};
	// null: live; empty: any archive; otherwise: preferred archive.
	String? _archiveToLoad;

	static const _kHighlightZero = 0.0;
	static const _kHighlightPartial = 0.35;
	static const _kHighlightFull = 1.0;

	/// Return whether any highlights were removed or promoted
	bool _updateHighlightedPosts({required bool restoring}) {
		final value = restoring ? _kHighlightPartial : _kHighlightFull;
		final lastSeenId = persistentState.lastSeenPostId ?? 0;
		bool anyChanged = false;
		_highlightPosts.removeWhere((id, v) {
			final remove = !persistentState.unseenPostIds.data.contains(id);
			anyChanged |= remove;
			return remove;
		});
		for (final newId in persistentState.unseenPostIds.data) {
			_highlightPosts[newId] ??= (newId > lastSeenId) ? _kHighlightFull : value;
			if (_highlightPosts[newId] == _kHighlightZero &&
					(zone.findPost(newId)?.edited?.isAfter(persistentState.lastOpenedTime) ?? false)) {
				_highlightPosts[newId] = _kHighlightFull;
				anyChanged = true;
			}
		}
		return anyChanged;
	}

	void _updateHotPostIds() {
		_hotPostIds.clear();
		if (persistentState.imageboard?.site.supportsPostUpvotes ?? false) {
			final upvotes = <int, int>{};
			for (final post in persistentState.thread?.posts_ ?? <Post>[]) {
				if (post.upvotes case final upv?) {
					upvotes[post.id] = upv;
					if (upvotes[post.parentId] case final parentUpv? when post.parentId != post.threadId && parentUpv > 0 && upv > (parentUpv + min(parentUpv * 1.4, 15))) {
						_hotPostIds.add(post.id);
					}
				}
			}
		}
		else {
			int totalPostsWithReplyCount = 0;
			int totalReplyCount = 0;
			for (final post in persistentState.thread?.posts_ ?? <Post>[]) {
				if (post.id != post.threadId && post.replyCount > 0) {
					totalPostsWithReplyCount++;
					totalReplyCount += post.replyCount;
				}
			}
			if (totalPostsWithReplyCount == 0) {
				return;
			}
			final threshold = (totalReplyCount / totalPostsWithReplyCount) * 3;
			_hotPostIds.addAll(persistentState.thread?.posts_.where((p) => p.id != p.threadId && p.replyCount > threshold).map((p) => p.id) ?? []);
		}
	}

	Future<void> _onThreadStateListenableUpdate() => _threadStateListenableUpdateMutex.protect(() async {
		final persistence = context.read<Persistence>();
		final savedPostsLength = persistentState.thread?.posts_.where((p) => persistence.getSavedPost(p) != null).length ?? 0;
		final hiddenMD5sLength = Persistence.settings.hiddenImageMD5s.length;
		final currentSnapshot = _PersistentThreadStateSnapshot.of(persistentState);
		if (persistentState.thread != null) {
			zone.addThread(persistentState.thread!);
		}
		bool forcePostUpdateCallbacks = false;
		if (currentSnapshot != _lastPersistentThreadStateSnapshot ||
				savedPostsLength != lastSavedPostsLength ||
				hiddenMD5sLength != lastHiddenMD5sLength) {
			if (currentSnapshot.thread?.identifier == _lastPersistentThreadStateSnapshot.thread?.identifier) {
				// We need to catch newPostIds filled in via thread setter
				// Since newPostIds is always subset of unseenPostIds, this is safe
				_updateHighlightedPosts(restoring: false);
			}
			_listController.state?.forceRebuildId++;
			await persistentState.thread?.preinit();
			setState(() {});
			forcePostUpdateCallbacks = true;
		}
		if (persistentState.thread != _lastPersistentThreadStateSnapshot.thread) {
			final tmpPersistentState = persistentState;
			_postUpdateCallbacks.add(() {
				if (mounted && persistentState == tmpPersistentState && !blocked) {
					int? newLastId;
					if (useTree) {
						final lastListIndex = _listController.lastVisibleIndex;
						if (lastListIndex != -1) {
							newLastId = _listController.items.take(lastListIndex).map((l) => l.item.id).fold<int>(0, max);
						}
					}
					else {
						newLastId = _listController.lastVisibleItem?.id;
					}
					if (newLastId != null && newLastId > 0) {
						tmpPersistentState.lastSeenPostId = max(tmpPersistentState.lastSeenPostId ?? 0, newLastId);
						tmpPersistentState.save();
						setState(() {});
					}
				}
			});
			_updateHotPostIds();
		}
		lastSavedPostsLength = savedPostsLength;
		lastHiddenMD5sLength = hiddenMD5sLength;
		_lastPersistentThreadStateSnapshot = currentSnapshot;
		if (forcePostUpdateCallbacks || _postUpdateCallbacks.isNotEmpty) {
			Future.microtask(_runPostUpdateCallbacks);
		}
	});

	bool get useTree => persistentState.useTree ?? context.read<Persistence>().browserState.useTree ?? context.read<ImageboardSite>().useTree;
	String? get archiveNameForUrl {
		if (persistentState.thread?.identifier == widget.thread) {
			return persistentState.thread?.archiveName;
		}
		return _archiveToLoad ?? widget.initiallyHintArchive ?? context.read<PersistentBrowserTab?>()?.initiallyHintArchive[widget.thread];
	}

	/// Returns whether a load was needed
	Future<bool> _ensurePostLoaded(int postId) async {
		bool loadedSomething = false;
		Post? post = persistentState.thread?.posts_.tryFirstWhere((p) => p.id == postId);
		final usesStubs = persistentState.thread?.posts_.any((p) => p.isStub) ?? false;
		if (usesStubs) {
			if (post?.isStub ?? true) {
				post = (await _updateWithStubItems([postId])).tryFirstWhere((p) => p.id == postId);
				await _listController.state?.acceptNewList(zone.findThread(persistentState.id)!.postsToShow.toList());
				loadedSomething = true;
			}
			if (post == null) {
				throw Exception('Could not get post');
			}
			if (post.parentId != null) {
				// Load up the chain
				if (post.parentId == -1) {
					if (mounted) {
						showToast(
							context: context,
							icon: CupertinoIcons.exclamationmark_triangle,
							message: 'Comment not found in thread!'
						);
					}
					throw Exception('No parent for post');
				}
				else {
					loadedSomething |= await _ensurePostLoaded(post.parentId!);
				}
			}
		}
		else if (post == null) {
			loadedSomething = true;
			if (context.read<ImageboardSite>().isPaged) {
				// This will find the page and load the post
				await _updateWithStubItems([postId]);
				await _listController.state?.acceptNewList(zone.findThread(persistentState.id)!.postsToShow.toList());
			}
			else {
				// Maybe not loaded yet?
				await _listController.update();
			}
		}
		return loadedSomething;
	}

	Future<void> _glowPost(int postId, {Duration duration = const Duration(seconds: 2)}) async {
		if (!mounted) {
			return;
		}
		_glowingPostId = postId;
		_glowingPostsAnimation.didUpdate();
		await Future.delayed(duration);
		if (mounted && _glowingPostId == postId) {
			_glowingPostId = null;
			_glowingPostsAnimation.didUpdate();
		}
	}

	Future<void> scrollToPost(int postId) => _blockAndScrollToPostIfNeeded(
		target: (postId, null),
		shouldBlock: false
	);

	Future<void> _blockAndScrollToPostIfNeeded({
		Duration delayBeforeScroll = Duration.zero,
		(int, double?)? target,
		bool shouldBlock = true
	}) => _scrollLock.protect(() async {
		if (persistentState.thread == null) {
			// too early to try to scroll
			return;
		}
		// Consume the pending jump even when an explicit target takes precedence.
		final initialPostId = context.read<PersistentBrowserTab?>()?.initialPostId.remove(widget.thread);
		final int postId;
		double? targetAlignment;
		bool glow = false;
		if (target != null) {
			postId = target.$1;
			targetAlignment = target.$2;
			glow = true;
		}
		else if (widget.initialPostId != null) {
			postId = widget.initialPostId!;
			glow = true;
		}
		else if (initialPostId != null) {
			postId = initialPostId;
			glow = true;
		}
		else if (persistentState.firstVisiblePostId != null) {
			postId = persistentState.firstVisiblePostId!;
			targetAlignment = persistentState.firstVisiblePostAlignment;
			if (postId == persistentState.threadId && (targetAlignment ?? 0) < 0.5) {
				if (_useAllDummies || blocked) {
					setState(() {
						_useAllDummies = false;
						blocked = false;
					});
				}
				return;
			}
		}
		else if (persistentState.lastSeenPostId != null) {
			postId = persistentState.lastSeenPostId!;
		}
		else {
			if (_useAllDummies || blocked) {
				setState(() {
					_useAllDummies = false;
					blocked = false;
				});
			}
			// Nothing to scroll to
			return;
		}
		if (persistentState.thread != null) {
			bool alignmentMatches() => _listController.isAtAlignment((p) => p.id == postId, alignment: targetAlignment);
			if (alignmentMatches()) {
				if (_useAllDummies || blocked) {
					setState(() {
						_useAllDummies = false;
						blocked = false;
					});
				}
				if (glow) {
					_glowPost(postId);
				}
				return;
			}
			setState(() {
				blocked = shouldBlock;
			});
			try {
				if (await _ensurePostLoaded(postId)) {
					// Need to rebuild with new post
					if (!mounted) return;
					setState(() {});
					await WidgetsBinding.instance.endOfFrame;
				}
				if (!mounted) return;
				if (alignmentMatches()) {
					if (_useAllDummies) {
						//await Future.delayed(const Duration(milliseconds: 500));
						// Need to realign after popping in proper items
						setState(() {
							_useAllDummies = false;
						});
						await _listController.animateTo(
							(post) => post.id == postId,
							// Lazy hack. but it works somehow to get to the unloadedPage stub
							orElseLast: postId.isNegative
								? (post) => post.id.isNegative && post.id > postId
								: (post) => post.id <= postId,
							alignment: targetAlignment ?? 0,
							duration: const Duration(milliseconds: 200)
						);
						await WidgetsBinding.instance.endOfFrame;
						if (!mounted) return;
					}
					setState(() {
						blocked = false;
					});
					return;
				}
				await Future.delayed(delayBeforeScroll);
				await WidgetsBinding.instance.endOfFrame;
				if (!mounted) return;
				await _listController.animateTo(
					(post) => post.id == postId,
					// Lazy hack. but it works somehow to get to the unloadedPage stub
					orElseLast: postId.isNegative
						? (post) => post.id.isNegative && post.id > postId
						: (post) => post.id <= postId,
					alignment: targetAlignment ?? 0,
					duration: const Duration(milliseconds: 200)
				);
				await WidgetsBinding.instance.endOfFrame;
				if (!mounted) return;
				if (_useAllDummies) {
					//await Future.delayed(const Duration(milliseconds: 500));
					// Need to realign after popping in proper items
					setState(() {
						_useAllDummies = false;
					});
					await WidgetsBinding.instance.endOfFrame;
					await _listController.animateTo(
						(post) => post.id == postId,
						// Lazy hack. but it works somehow to get to the unloadedPage stub
						orElseLast: postId.isNegative
							? (post) => post.id.isNegative && post.id > postId
							: (post) => post.id <= postId,
						alignment: targetAlignment ?? 0,
						duration: const Duration(milliseconds: 1)
					);
					await WidgetsBinding.instance.endOfFrame;
					if (!mounted) return;
				}
				final offset = ((_listController.state?.updatingNow.value != null) ? 64 : 0);
				final remainingPx = (_listController.scrollController?.position.extentAfter ?? 9999) - offset;
				if (remainingPx > 0 && remainingPx < 32) {
					// Close to the end, just round-to there
					_listController.scrollController!.position.jumpTo(_listController.scrollController!.position.maxScrollExtent - offset);
				}
				if (glow) {
					_glowPost(postId);
				}
			}
			catch (e, st) {
				print('${widget.thread} Error scrolling');
				print(e);
				print(st);
			}
			if (mounted) {
				setState(() {
					blocked = false;
					_useAllDummies = false;
				});
			}
		}
	});

	void _maybeUpdateWatch() {
		final notifications = context.read<Notifications>();
		final threadWatch = persistentState.threadWatch;
		if (threadWatch != null && persistentState.thread != null) {
			_checkForeground();
			notifications.updateLastKnownId(threadWatch, persistentState.thread!.posts_.last.id, foreground: _foreground);
		}
	}

	void _checkForeground() {
		_foreground = mounted && switch (context.ifMounted?.read<MasterDetailHint?>()) {
			null =>
				// Dev board in settings
				context.read<ChanTabs?>()?.mainTabIndex == 4,
			MasterDetailHint hint =>
				hint.primaryInterceptorKey.currentState?.primaryScrollControllerTracker.value != null
		};
	}

	void _onSlowScroll() {
		final lastIndex = _listController.lastVisibleIndex;
		_checkForeground();
		if (
			persistentState.thread != null &&
			!blocked && lastIndex != -1 && _foreground &&
			// Not auto-scrolling
			!(_listController.scrollController?.activityIsDriven ?? false) &&
			_listController.currentTargetIndex == null
		) {
			final lastItem = _listController.getItem(lastIndex);
			_lastSeenIndex = max(lastIndex, _lastSeenIndex ?? lastIndex);
			final newLastSeen = lastItem.id;
			if (newLastSeen > (persistentState.lastSeenPostId ?? 0)) {
				persistentState.lastSeenPostId = newLastSeen;
				runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
			}
			final firstIndex = _listController.firstVisibleIndex;
			if (firstIndex != -1) {
				_firstSeenIndex = min(firstIndex, _firstSeenIndex ?? firstIndex);
				final firstItem = _listController.getItem(firstIndex);
				final firstVisibleId = firstItem.isSyntheticParentOfId ?? firstItem.item.id;
				if (persistentState.firstVisiblePostId != firstVisibleId) {
					runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
				}
				persistentState.firstVisiblePostId = firstVisibleId;
				persistentState.firstVisiblePostAlignment = _listController.getItemAlignment(firstIndex);
			}
			final i0 = _firstSeenIndex;
			final i1 = _lastSeenIndex;
			if (i0 != null && i1 != null && i0 <= i1) {
				final items = _listController.items.toList();
				final i0Clamped = i0.clamp(0, items.length - 1);
				final seenIds = items.sublist(i0Clamped, i1.clamp(i0Clamped, items.length - 1) + 1)
														 .where((p) => p.isSyntheticParentOfId == null && !_listController.isItemHidden(p).isHidden && p.representsUnloadedPages.isEmpty)
														 .expand((p) => [p.item.id, ...p.representsKnownStubChildren]);
				final lengthBefore = persistentState.unseenPostIds.data.length;
				persistentState.unseenPostIds.data.removeAll(seenIds);
				if (lengthBefore != persistentState.unseenPostIds.data.length) {
					persistentState.didUpdate();
					_indicatorKey.currentState?._updateCounts();
					runWhenIdle(const Duration(milliseconds: 250), persistentState.save);
				}
			}
		}
		else if (blocked) {
			_firstSeenIndex = null;
			_lastSeenIndex = null;
		}
	}

	Future<void> _checkAttachmentCache((Post, Attachment) item) async {
		final (post, attachment) = item;
		if (_cached[attachment] == _AttachmentCachingStatus.cached) return;
		if (attachment.type == AttachmentType.pdf || attachment.type == AttachmentType.url) {
			_cached[attachment] = _AttachmentCachingStatus.uncacheable;
			return;
		}
		if (post.isDeleted) {
			_cached[attachment] = _AttachmentCachingStatus.willNotAutoCache;
			return;
		}
		_cached[attachment] = switch (await (await AttachmentCache.optimisticallyFindFile(attachment))?.exists()) {
			true => _AttachmentCachingStatus.cached,
			null || false => _cached[attachment] ?? _AttachmentCachingStatus.uncached
		};
	}

	Future<void> _updateCached({required bool onscreenOnly}) async {
		final attachments = (onscreenOnly ? _listController.visibleItems : _listController.items).expand((p) => p.item.attachments.map((a) => (p.item, a))).toSet();
		await Future.wait(attachments.map(_checkAttachmentCache));
	}

	Future<void> _cacheAttachments({required bool automatic}) async {
		final settings = Settings.instance;
		await _updateCached(onscreenOnly: false);
		if (!mounted) {
			return;
		}
		_cachingQueue.clear();
		_cachingQueue.addAll(_cached.entries.where((e) => e.value == _AttachmentCachingStatus.uncached).map((e) => e.key));
		int newlyRateLimited = 0;
		while (_cachingQueue.isNotEmpty) {
			if (!mounted) {
				break;
			}
			if (automatic && !settings.autoCacheAttachments) {
				_cachingQueue.clear();
				showToast(
					context: context,
					icon: Icons.cell_tower,
					message: 'Stopping preload'
				);
				_indicatorKey.currentState?.setState(() {});
				break;
			}
			final attachment = _cachingQueue.removeAt(0);
			if (attachment.isRateLimited) {
				// Shouldn't preload as it will probably ban us from the server for too many requests
				newlyRateLimited++;
				_cached[attachment] = _AttachmentCachingStatus.willNotAutoCache;
				continue;
			}
			final controller = AttachmentViewerController(
				context: context,
				attachment: attachment,
				imageboard: context.read<Imageboard>()
			);
			try {
				await controller.preloadFullAttachment();
			}
			catch (e) {
				_checkForeground();
				if (mounted && _foreground) {
					showToast(
						context: context,
						message: 'Error getting attachment: ${e.toStringDio()}',
						icon: CupertinoIcons.exclamationmark_triangle
					);
				}
			}
			if (persistentState.savedTime != null) {
				// Saved thread attachments should survive cache clearing
				await AttachmentCache.cachePermanently(attachment);
			}
			_cached[attachment] = _AttachmentCachingStatus.cached;
			_indicatorKey.currentState?.setState(() {});
		}
		final count = automatic ? newlyRateLimited : _cached.values.countOf(_AttachmentCachingStatus.willNotAutoCache);
		if (mounted && count > 0) {
			showToast(
				context: context,
				message: 'Skipped caching ${describeCount(count, 'file')} (${persistentState.thread?.archiveName ?? 'archive'} has rate limits)',
				icon: CupertinoIcons.exclamationmark_circle
			);
		}
	}

	Future<void> _cacheAttachmentsPermanently() async {
		final thread = persistentState.thread;
		if (thread == null) {
			return;
		}
		final attachments = <Attachment>{
			...thread.attachments,
			for (final post in thread.posts_) ...post.attachments_
		};
		for (final attachment in attachments) {
			if (!mounted) {
				break;
			}
			await AttachmentCache.cachePermanently(attachment);
		}
	}

	void _onAttachmentCache((Attachment, Object) obj) {
		final post = persistentState.thread?.posts_.tryFirstWhere((p) => p.attachments.contains(obj.$1));
		if (post != null) {
			_checkAttachmentCache((post, obj.$1));
		}
	}

	void _onPostSeenFromZone(int id) {
		if (persistentState.unseenPostIds.data.remove(id)) {
			// The post was offscreen, also remove it from newPostIds
			// so the unread counter makes more sense when we scroll down to see it
			_highlightPosts.remove(id);
			runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
			_indicatorKey.currentState?._updateCounts();
		}
	}

	Future<void> _waitForProperListBuild() async {
		await _listController.waitForItemBuild(0);
		await _listController.updatingNow.waitUntil((v) => v == null);
		if (_listController.itemsLength > 1 && _listController.getItemEndAlignment(0) < 1) {
			// Wait for new visible items to build
			await _listController.waitForItemBuild(1);
		}
	}

	Future<void> _maybeInitialAutoTranslate(Thread? thread) async {
		if (thread != null && persistentState.autoTranslate && persistentState.identifier == thread.identifier) {
			_ensureAllTranslated(thread.postsToShow.toList(), interactive: false);
		}
	}

	@override
	void initState() {
		super.initState();
		_glowingPostsAnimation = EasyListenable();
		_listController = RefreshableListController();
		persistentState = context.read<Persistence>().getThreadState(widget.thread, updateOpenedTime: true);
		_lastPersistentThreadStateSnapshot = _PersistentThreadStateSnapshot.of(persistentState);
		if (persistentState.thread case final thread?) {
			Future.microtask(() => _maybeInitialAutoTranslate(thread));
		}
		else {
			final stateToLoad = persistentState;
			stateToLoad.ensureThreadLoaded().then((thread) {
				if (!mounted || persistentState != stateToLoad) return;
				_archiveToLoad ??= thread?.archiveName;
				_onThreadStateListenableUpdate();
				_maybeInitialAutoTranslate(thread);
			});
		}
		_archiveToLoad = widget.initiallyForceArchive ?? context.read<PersistentBrowserTab?>()?.initiallyForceArchive[widget.thread] ?? persistentState.thread?.archiveName;
		persistentState.save();
		_maybeUpdateWatch();
		persistentState.thread?.preinit();
		final imageboard = context.read<Imageboard>();
		final threadFromCatalogCache = imageboard.site.getThreadFromCatalogCache(widget.thread);
		zone = PostSpanRootZoneData.multi(
			primaryThread: widget.thread,
			style: useTree ? PostSpanZoneStyle.tree : PostSpanZoneStyle.linear,
			threads: [
				if (persistentState.thread != null) persistentState.thread!
				else if (threadFromCatalogCache != null && !imageboard.site.isPaged) threadFromCatalogCache
			],
			imageboard: imageboard,
			semanticRootIds: [widget.boardSemanticId, 0],
			onNeedScrollToPost: (post) async {
				_weakNavigatorKey.currentState!.popAllExceptFirst();
				if (post.threadIdentifier == widget.thread) {
					await Future.wait([
						Future.delayed(const Duration(milliseconds: 150)),
						_ensurePostLoaded(post.id)
					]);
					setState(() {});
					_listController.state?.closeSearch();
					await WidgetsBinding.instance.endOfFrame;
					await _listController.animateTo((val) => val.id == post.id);
					await _glowPost(post.id);
				}
				else {
					(context.read<GlobalKey<NavigatorState>?>()?.currentState ?? Navigator.of(context)).push(adaptivePageRoute(
						builder: (ctx) => ImageboardScope(
							imageboardKey: null,
							imageboard: context.read<Imageboard>(),
							overridePersistence: context.read<Persistence>(),
							child: ThreadPage(
								thread: post.threadIdentifier,
								initialPostId: post.id,
								boardSemanticId: -1
							)
						)
					));
				}
			},
			onPostLoadedFromArchive: _onPostLoadedFromArchive,
			isPostOnscreen: (id) {
				if (_weakNavigatorKey.currentState?.stack.isNotEmpty ?? false) {
					// No posts visible, something is covering them
					return false;
				}
				final post = zone.findPost(id);
				if (post == null) {
					return false;
				}
				return _listController.isOnscreen(post);
			},
			onPostSeen: _onPostSeenFromZone,
			shouldHighlightPost: _shouldHighlightPost,
			glowOtherPost: (id, glow) {
				if (glow) {
					_glowingPostId = id;
					_glowingPostsAnimation.didUpdate();
				}
				else if (_glowingPostId == id) {
					_glowingPostId = null;
					_glowingPostsAnimation.didUpdate();
				}
			},
			onNeedUpdateWithStubItems: (ids) async {
				await _updateWithStubItems(ids);
				await _listController.state?.acceptNewList(zone.findThread(persistentState.id)!.postsToShow.toList());
			}
		);
		_updateHotPostIds();
		Future.delayed(const Duration(milliseconds: 50), () {
			if (mounted) {
				_threadStateListenable?.removeListener(_onThreadStateListenableUpdate);
				(_threadStateListenable = context.read<Persistence>().listenForPersistentThreadStateChanges(widget.thread))
					.addListener(_onThreadStateListenableUpdate);
			}
		});
		_listController.slowScrolls.addListener(_onSlowScroll);
		context.read<PersistentBrowserTab?>()?.threadPageState = this;
		if (!(context.read<MasterDetailLocation?>()?.twoPane ?? false) &&
		    persistentState.lastSeenPostId != null &&
				(persistentState.thread?.posts_.length ?? 0) > 20 &&
				persistentState.firstVisiblePostId != persistentState.id) {
			_useAllDummies = true;
			blocked = true;
			_scrollIfWarranted(switch (Navigator.of(context).currentRoute) {
				TransitionRoute tr => tr.transitionDuration,
				_ => const Duration(milliseconds: 500)
			});
		}
		else {
			_scrollIfWarranted();
		}
		_searching |= widget.initialSearch?.isNotEmpty ?? false;
		if (Settings.instance.autoCacheAttachments) {
			_waitForProperListBuild().then((_) => _cacheAttachments(automatic: true));
		}
		else {
			_waitForProperListBuild().then((_) => _updateCached(onscreenOnly: false));
		}
		_cacheSubscription = AttachmentCache.stream.listen(_onAttachmentCache);
		_updateHighlightedPosts(restoring: true);
		if (persistentState.disableUpdates) {
			_checkForNewGeneral();
			_loadReferencedThreads(persistentState.thread, setStateAfterwards: true);
		}
	}

	@override
	void didUpdateWidget(ThreadPage oldWidget) {
		super.didUpdateWidget(oldWidget);
		if (widget.thread != oldWidget.thread) {
			_pendingUpdateHapticFeedback = false;
			_cached.clear();
			_cachingQueue.clear();
			_passedFirstLoad = false;
			_ensureAllTranslatedError = null;
			_threadStateListenable?.removeListener(_onThreadStateListenableUpdate);
			(_threadStateListenable = context.read<Persistence>().listenForPersistentThreadStateChanges(widget.thread))
				.addListener(_onThreadStateListenableUpdate);
			_suggestedNewGeneral = null;
			_rejectedNewGeneralSuggestion = null;
			_weakNavigatorKey.currentState!.popAllExceptFirst();
			persistentState.save(); // Save old state in case it had pending scroll update to save
			persistentState = context.read<Persistence>().getThreadState(widget.thread, updateOpenedTime: true);
			final stateToLoad = persistentState;
			stateToLoad.ensureThreadLoaded().then((thread) {
				if (!mounted || persistentState != stateToLoad) return;
				_archiveToLoad ??= thread?.archiveName;
				_onThreadStateListenableUpdate();
				_maybeInitialAutoTranslate(thread);
			});
			_archiveToLoad = widget.initiallyForceArchive ?? context.read<PersistentBrowserTab?>()?.initiallyForceArchive[widget.thread] ?? persistentState.thread?.archiveName;
			final oldZone = zone;
			Future.delayed(const Duration(milliseconds: 100), () => oldZone.dispose());
			final imageboard = context.read<Imageboard>();
			final threadFromCatalogCache = imageboard.site.getThreadFromCatalogCache(widget.thread);
			zone = PostSpanRootZoneData.multi(
				primaryThread: widget.thread,
				threads: [
					if (persistentState.thread != null) persistentState.thread!
					else if (threadFromCatalogCache != null && !imageboard.site.isPaged) threadFromCatalogCache
				],
				imageboard: imageboard,
				onNeedScrollToPost: oldZone.onNeedScrollToPost,
				onPostLoadedFromArchive: oldZone.onPostLoadedFromArchive,
				isPostOnscreen: oldZone.isPostOnscreen,
				glowOtherPost: oldZone.glowOtherPost,
				onPostSeen: oldZone.onPostSeen,
				shouldHighlightPost: _shouldHighlightPost,
				onNeedUpdateWithStubItems: oldZone.onNeedUpdateWithStubItems,
				semanticRootIds: [widget.boardSemanticId, 0],
				style: oldZone.style
			);
			_updateHotPostIds();
			_maybeUpdateWatch();
			if ((persistentState.firstVisiblePostAlignment ?? 0) < 0) {
				// Scrolled down somewhat
				blocked = true;
			}
			_scrollIfWarranted();
			if (Settings.instance.autoCacheAttachments) {
				_waitForProperListBuild().then((_) => _cacheAttachments(automatic: true));
			}
			_highlightPosts.clear();
			_updateHighlightedPosts(restoring: true);
			if (persistentState.disableUpdates) {
				_checkForNewGeneral();
				_loadReferencedThreads(persistentState.thread, setStateAfterwards: true);
			}
			setState(() {});
		}
		else {
			if (widget.initialPostId != oldWidget.initialPostId && widget.initialPostId != null) {
				_ensurePostLoaded(widget.initialPostId!).then((_) async {
					setState(() {});
					await WidgetsBinding.instance.endOfFrame;
					await _listController.animateTo((post) => post.id == widget.initialPostId!, orElseLast: (post) => post.id <= widget.initialPostId!, alignment: 0.0, duration: const Duration(milliseconds: 500));
					await _glowPost(widget.initialPostId!);
				});
			}
			if (widget.initiallyForceArchive != oldWidget.initiallyForceArchive && widget.initiallyForceArchive != null) {
				loadFromArchive(widget.initiallyForceArchive);
			}
		}
		_searching |= widget.initialSearch?.isNotEmpty ?? false;
	}

	@override
	void didChangeDependencies() {
		super.didChangeDependencies();
		_checkForeground();
		setHandoffUrl(_foreground ? context.read<ImageboardSite>().getWebUrl(
			board: widget.thread.board,
			threadId: widget.thread.id,
			archiveName: archiveNameForUrl
		) : null);
	}

	Future<void> _scrollIfWarranted([Duration delayBeforeScroll = Duration.zero]) async {
		final int? explicitScrollToId = widget.initialPostId ?? context.read<PersistentBrowserTab?>()?.initialPostId[widget.thread];
		if (explicitScrollToId != widget.thread.id && (explicitScrollToId != null || !(useTree && context.read<ImageboardSite>().useTree && persistentState.firstVisiblePostId == null))) {
			await _blockAndScrollToPostIfNeeded(delayBeforeScroll: delayBeforeScroll);
		}
		else {
			if (explicitScrollToId == widget.thread.id) {
				context.read<PersistentBrowserTab?>()?.initialPostId.remove(widget.thread);
				_glowPost(widget.thread.id);
			}
			if (_useAllDummies || blocked) {
				setState(() {
					blocked = false;
					_useAllDummies = false;
				});
			}
		}
	}

	void _showGallery({
		bool initiallyShowChrome = false,
		TaggedAttachment? initialAttachment,
		bool initiallyShowGrid = false
	}) {
		final imageboard = context.read<Imageboard>();
		final commonParentIds = [widget.boardSemanticId, 0];
		List<TaggedAttachment> attachments = _listController.items.expand((item) {
			if (item.isSyntheticParentOfId != null || item.representsStubChildren || _listController.isItemHidden(item).isDuplicate) {
				return const <TaggedAttachment>[];
			}
			return item.item.attachments.map((a) => TaggedAttachment(
				attachment: a,
				semanticParentIds: commonParentIds.followedBy(item.parentIds),
				imageboard: imageboard,
				postId: item.item.id
			));
		}).toList();
		if (initialAttachment != null && useTree && !attachments.contains(initialAttachment)) {
			final tapped = initialAttachment;
			final index = attachments.indexWhere((attachment) =>
				attachment.imageboard.key == tapped.imageboard.key &&
				attachment.postId == tapped.postId && attachment.attachment.id == tapped.attachment.id);
			if (index != -1) {
				// A synthetic parent has a different ancestry from the original.
				// Keep the attachment's position but use the tapped thumbnail's Hero tag.
				attachments[index] = tapped;
			}
		}
		if (!attachments.contains(initialAttachment)) {
			final hiddenAttachments = _listController.state?.filteredValues.expand((item) => item.item.attachments.map((a) => TaggedAttachment(
				attachment: a,
				semanticParentIds: commonParentIds.followedBy(item.parentIds),
				imageboard: imageboard,
				postId: item.item.id
			))).toList() ?? [];
			if (hiddenAttachments.contains(initialAttachment)) {
				attachments = hiddenAttachments;
			}
		}
		else {
			// Dedupe
			final found = <Attachment, TaggedAttachment>{};
			int startIndex = -1;
			if (useTree && initialAttachment != null) {
				startIndex = attachments.indexOf(initialAttachment);
				found[initialAttachment.attachment] = initialAttachment;
			}
			if (startIndex == -1) {
				for (final a in attachments) {
					found.putIfAbsent(a.attachment, () => a);
				}
			}
			else {
				final limit = max(startIndex, attachments.length - startIndex);
				for (int i = 1; i <= limit; i++) {
					final high = startIndex + i;
					if (high < attachments.length) {
						found.putIfAbsent(attachments[high].attachment, () => attachments[high]);
					}
					final low = startIndex - i;
					if (low >= 0) {
						found.putIfAbsent(attachments[low].attachment, () => attachments[low]);
					}
				}
			}
			attachments.removeWhere((a) => found[a.attachment] != a);
		}
		showGalleryPretagged(
			context: context,
			attachments: attachments,
			posts: {
				for (final item in _listController.items)
					for (final attachment in item.item.attachments)
						attachment: persistentState.imageboard!.scope(item.item)
			},
			zone: zone,
			replyBoxZone: _replyBoxZone,
			initiallyShowChrome: initiallyShowChrome,
			initiallyShowGrid: initiallyShowGrid,
			initialAttachment: initialAttachment,
			onChange: (attachment) {
				if (!_listController.scrollControllerPositionLooksGood) {
					return;
				}
				if (_listController.state?.searching ?? false) {
					return;
				}
				_listController.animateToIfOffscreen((p) => p.id == attachment.postId);
			},
			heroOtherEndIsBoxFitCover: Settings.instance.squareThumbnails
		);
	}

	void _showGalleryFromNextImage({
		bool initiallyShowGrid = false
	}) {
		if (Settings.instance.showImages(context, widget.thread.board)) {
			RefreshableListItem<Post>? nextPostWithImage = _listController.items.skip(_listController.firstVisibleIndex).tryFirstWhere((p) => p.item.attachments.isNotEmpty);
			nextPostWithImage ??= _listController.items.take(_listController.firstVisibleIndex).tryFirstWhere((p) => p.item.attachments.isNotEmpty);
			if (nextPostWithImage != null) {
				_showGallery(
					initialAttachment: TaggedAttachment(
						attachment: nextPostWithImage.item.attachments.first,
						semanticParentIds: [widget.boardSemanticId, 0].followedBy(nextPostWithImage.parentIds),
						imageboard: context.read<Imageboard>(),
						postId: nextPostWithImage.item.id
					),
					initiallyShowGrid: initiallyShowGrid
				);
			}
		}
	}

	Widget _limitCounter(int value, int? maximum) {
		if (maximum != null && maximum > 1 && (value >= maximum * 0.8)) {
			return Text('$value / $maximum', style: TextStyle(
				color: value >= maximum ? Colors.red : null
			));
		}
		else {
			return Text('$value ');
		}
	}

	Future<void> _onPostLoadedFromArchive(Post asArchived) async {
		final thread = persistentState.thread;
		if (persistentState.identifier == asArchived.threadIdentifier && thread != null) {
			final newInsert = zone.findPost(asArchived.id) == null;
			final oldPost = thread.posts_.tryFirstWhere((post) => post.id == asArchived.id);
			bool needToSave = !asArchived.isStub && oldPost?.isStub != false &&
				persistentState.recordTreeLateArrival(asArchived.id);
			thread.mergePosts(null, [asArchived], context.read<ImageboardSite>());
			if (newInsert) {
				_highlightPosts[asArchived.id] = _kHighlightFull;
				needToSave |= persistentState.unseenPostIds.data.add(asArchived.id);
			}
			zone.addThread(thread);
			_updateHotPostIds();
			await persistentState.didMutateThread();
			if (needToSave) await persistentState.save();
			await _listController.state?.acceptNewList(thread.postsToShow.toList());
			setState(() {});
		}
	}

	Future<void> loadFromArchive(String? archiveToLoad) async {
		setState(() => _archiveToLoad = archiveToLoad);
		await _listController.blockAndUpdate();
	}

	Future<void> _switchToLive() async {
		if (persistentState.thread?.isDeleted == true || persistentState.thread?.isArchived == true) {
			persistentState.thread?.isDeleted = false;
			persistentState.thread?.isArchived = false;
			persistentState.didMutateThread();
		}
		await loadFromArchive(null);
	}

	Future<void> _tapWatchButton({required bool long}) async {
		if (_showingWatchMenu) {
			return;
		}
		final notifications = context.read<Notifications>();
		final watch = persistentState.threadWatch;
		final defaultThreadWatch = Settings.instance.defaultThreadWatch;
		if (defaultThreadWatch == null || long || !(watch?.settingsEquals(defaultThreadWatch) ?? true)) {
			_showingWatchMenu = true;
			await _weakNavigatorKey.currentState?.push(ThreadWatchControlsPage(
				thread: widget.thread
			));
			_showingWatchMenu = false;
			return;
		}
		if (watch == null) {
			notifications.subscribeToThread(
				thread: widget.thread,
				lastSeenId: persistentState.lastSeenPostId ?? widget.thread.id,
				localYousOnly: defaultThreadWatch.localYousOnly,
				pushYousOnly: defaultThreadWatch.pushYousOnly,
				youIds: persistentState.youIds,
				push: defaultThreadWatch.push,
				foregroundMuted: defaultThreadWatch.foregroundMuted,
				notifyOnSecondLastPage: defaultThreadWatch.notifyOnSecondLastPage,
				notifyOnLastPage: defaultThreadWatch.notifyOnLastPage,
				notifyOnDead: defaultThreadWatch.notifyOnDead
			);
		}
		else {
			notifications.unsubscribeFromThread(widget.thread);
		}
		setState(() {});
	}

	Future<void> _checkForNewGeneral() async {
		if (widget.onWantChangeThread == null) {
			// Not possible to switch thread
			return;
		}
		final imageboard = context.read<Imageboard>();
		if (!(persistentState.disableUpdates ||
			    (persistentState.thread?.replyCount ?? 1) >
					 ((imageboard.persistence.maybeGetBoard(widget.thread.board)?.threadCommentLimit ?? 9999999) - 5))) {
		  // No reason to check yet
			return;
		}
		final match = newGeneralPattern.firstMatch('${persistentState.thread?.title} ${persistentState.thread?.posts_.tryFirst?.name} ${persistentState.thread?.posts_.tryFirst?.text}');
		if (match == null) {
			// no /general/ found
			return;
		}
		final innerPattern = match.group(1)!.toLowerCase();
		if (imageboard.persistence.maybeGetBoard(innerPattern) != null) {
			// This is just someone typing the name of a board
			return;
		}
		final pattern = match.group(0)!.toLowerCase();
		if (_suggestedNewGeneral?.$2 == pattern) {
			// Already have a suggested general
			return;
		}
		await WidgetsBinding.instance.endOfFrame; // Hack - let board win lock first
		if (!mounted) return;
		final catalog = await imageboard.site.getCatalog(widget.thread.board, priority: _priority, acceptCached: CacheConstraints(
			fetchedOnOrAfter: DateTime.now().subtract(const Duration(seconds: 30))
		));
		if (!mounted) return;
		ThreadIdentifier candidate = widget.thread;
		for (final thread in catalog.threads.values) {
			if (thread.id > candidate.id) {
				final threadPattern = newGeneralPattern.firstMatch('${thread.title} ${thread.posts_.tryFirst?.name} ${thread.posts_.tryFirst?.text}')?.group(0)?.toLowerCase();
				if (threadPattern == pattern) {
					candidate = thread.identifier;
				}
			}
		}
		if (candidate != widget.thread && candidate != _rejectedNewGeneralSuggestion) {
			setState(() {
				_suggestedNewGeneral = (candidate, pattern);
			});
		}
	}

	Future<bool> _loadReferencedThreads(Thread? newThread, {bool setStateAfterwards = false, CancelToken? cancelToken}) async {
		final imageboard = context.read<Imageboard>();
		final tmpZone = zone;
		if (newThread == null || tmpZone.primaryThread != newThread.identifier) {
			// The thread switched
			return false;
		}
		final crossThreads = <ThreadIdentifier, Set<int>>{};
		for (final id in newThread.posts.expand((p) => p.referencedPostIdentifiers)) {
			if (id.threadId == newThread.id || id.postId == id.threadId || id.board != newThread.board) {
				continue;
			}
			crossThreads.putIfAbsent(id.thread, () => {}).add(id.postId);
		}
		// Only fetch threads with multiple cross-referenced posts
		bool loadedAnything = false;
		crossThreads.removeWhere((thread, postIds) => postIds.length < 2);
		for (final pair in crossThreads.entries) {
			final id = pair.key;
			final postIds = pair.value;
			if (tmpZone.findThread(id.id) != null) {
				// This thread is already fetched
				continue;
			}
			loadedAnything = true;
			// Best to create the threadState so that PostRow stuff works
			final threadState = imageboard.persistence.getThreadState(id, initiallyHideFromHistory: true);
			final cachedThread = await threadState.getThread();
			if (cachedThread != null && postIds.every((neededId) => cachedThread.posts_.any((p) => p.id == neededId))) {
				// Thread is already cached, and it has all the posts we need
				tmpZone.addThread(cachedThread);
				continue;
			}
			try {
				final newThread = await imageboard.site.getThread(id, priority: _priority, cancelToken: cancelToken);
				threadState.thread = newThread;
				tmpZone.addThread(newThread);
			}
			catch (e, st) {
				print(e);
				print(st);
			}
		}
		if (setStateAfterwards && mounted) {
			setState(() {});
		}
		return loadedAnything;
	}

	Future<void> _ensureAllTranslated(List<Post> posts, {required bool interactive}) async {
		final originalError = _ensureAllTranslatedError;
		if (originalError?.$1 case e when !interactive && (e is TranslationQuotaExhaustedException || e is NativeTranslationNeedsInteractionException)) {
			// No reason to change the situation
			throw e;
		}
		try {
			_ensureAllTranslatedError = null;
			setState(() {});
			for (final method in zone.postSortingMethods) {
				mergeSort(posts, compare: method);
			}
			for (final post in posts) {
				final current = zone.translatedPost(post.id);
				// Maybe retry if they downloaded the model again
				if (current == null || current.error is NativeTranslationNeedsInteractionException || current.error is NativeTranslationCancelledException) {
					try {
						await zone.translatePost(post, interactive: interactive);
					}
					on TranslationQuotaExhaustedException {
						// Maybe try rest, they could be translated locally
						if (!nativeTranslationSupported) {
							rethrow;
						}
					}
					on NativeTranslationNeedsInteractionException catch (e, st) {
						// Save the missing language, but continue to translate other posts
						_ensureAllTranslatedError ??= (e, st);
					}
				}
			}
		}
		on NativeTranslationCancelledException {
			// Probably they went from needsInteraction -> cancel
			_ensureAllTranslatedError = originalError;
			if (mounted) setState(() {});
		}
		catch (e, st) {
			_ensureAllTranslatedError = (e, st);
		}
		finally {
			if (_ensureAllTranslatedError case (Object e, StackTrace st) when mounted && e is! NativeTranslationNeedsInteractionException) {
				if (interactive) {
					alertError(context, e, st, actions: {
						if (e is! TranslationQuotaExhaustedException) 'Retry': () => _ensureAllTranslated(posts, interactive: true)
					});
				}
				else if (_foreground) {
					showToast(
						context: context,
						icon: Icons.translate,
						message: 'Translation failed',
						easyButton: switch (e) {
							 NativeTranslationNeedsInteractionException e2 => ('Download ${e2.fromLanguageFull ?? e2.fromLanguageCode} model', () => _ensureAllTranslated(posts, interactive: true)),
							 Object e => ('Details', () => alertError(context, e, st, actions: {
									if (e is! TranslationQuotaExhaustedException) 'Retry': () => _ensureAllTranslated(posts, interactive: true)
							 }))
						}
					);
				}
				setState(() {});
			}
		}
	}

	Future<Thread> _getUpdatedThread(CancelToken? cancelToken) async {
		if (_updateHighlightedPosts(restoring: false)) {
			_listController.state?.forceRebuildId++;
			setState(() {});
		}
		final tmpPersistentState = persistentState;
		final site = context.read<ImageboardSite>();
		final settings = Settings.instance;
		final notifications = context.read<Notifications>();
		final oldThread = tmpPersistentState.thread;
		final bool firstLoad = oldThread == null;
		final initiallyHintArchive = widget.initiallyHintArchive ?? context.read<PersistentBrowserTab?>()?.initiallyHintArchive[widget.thread];
		// The thread might switch in this interval
		_checkForeground();
		Thread newThread;
		if (_archiveToLoad case final requestedArchiveName?) {
			newThread = await site.getThreadFromArchive(
				widget.thread,
				priority: _priority,
				cancelToken: cancelToken,
				archiveName: requestedArchiveName,
				isArchived: null
			);
		}
		else {
			try {
				final lastUpdatedTime = oldThread?.lastUpdatedTime ?? oldThread?.posts_.tryLast?.time;
				if (oldThread != null && oldThread.posts_.length >= (oldThread.replyCount + 1) && lastUpdatedTime != null && oldThread.archiveName == null) {
					final tail = await site.getThreadTail(
						oldThread,
						lastUpdatedTime,
						variant: tmpPersistentState.variant,
						priority: _priority,
						cancelToken: cancelToken
					);
					final updatedFromTail = tail?.applyTo(oldThread);
					if (updatedFromTail != null) {
						newThread = updatedFromTail;
					}
					else {
						newThread = await site.getThreadIfModifiedSince(
							widget.thread,
							lastUpdatedTime,
							variant: tmpPersistentState.variant,
							priority: _priority,
							cancelToken: cancelToken
						) ?? oldThread;
					}
					await site.updatePageNumber(newThread, priority: _priority, cancelToken: cancelToken);
				} 
				else {
					newThread = await site.getThread(
						widget.thread,
						variant: tmpPersistentState.variant,
						priority: _priority,
						cancelToken: cancelToken
					);
				}
			}
			catch (e, st) {
				if (e is ThreadNotFoundException && initiallyHintArchive != null && site.archives.isNotEmpty) {
					newThread = await site.getThreadFromArchive(
						widget.thread,
						priority: _priority,
						cancelToken: cancelToken,
						archiveName: initiallyHintArchive,
						isArchived: true
					);
				}
				else {
					final cached = firstLoad ? (tmpPersistentState.thread ?? await Persistence.getCachedThread(tmpPersistentState.imageboardKey, widget.thread.board, widget.thread.id)) : null;
					if (cached != null && (e is ThreadNotFoundException || (settings.isNetworkDown && e is DioError))) {
						// Deleted thread or no connectivity - fall back to last cached copy
						if (e is ThreadNotFoundException) {
							cached.isDeleted = true;
							cached.isArchived = true;
						}
						newThread = cached;
					}
					else {
						if (e is ThreadNotFoundException) {
							if (site.archives.isEmpty) {
								tmpPersistentState.thread?.isDeleted = true;
								_listController.state?.forceRebuildId++;
								setState(() {});
							}
							if (!firstLoad && tmpPersistentState.savedTime == null) {
								// The thread just died in front of us. Warn that it won't
								// be readable again unless it is saved for offline use.
								showToast(
									context: context,
									icon: CupertinoIcons.trash,
									message: 'Thread was deleted',
									easyButton: (
										'Save offline',
										() {
											tmpPersistentState.savedTime = DateTime.now();
											tmpPersistentState.save();
											_cacheAttachmentsPermanently();
											setState(() {});
										}
									)
								);
							}
						}
						Error.throwWithStackTrace(e, st);
					}
				}
			}
		}
		if (!mounted) throw StateError('Thread page disposed');
		bool shouldScroll = false;
		final watch = tmpPersistentState.threadWatch;
		if (watch != null && newThread.identifier == widget.thread && mounted) {
			_checkForeground();
			notifications.updateLastKnownId(watch, newThread.posts_.last.id, foreground: _foreground);
		}
		await _listController.waitUntilDoneAutoScrolling(cancelToken: cancelToken);
		if (tmpPersistentState.thread != null || newThread.archiveName == null && !identical(newThread, tmpPersistentState.thread)) {
			// Don't try to merge catalogCache onto archived thread, it will think weAreOldThread
			newThread.mergePosts(
				tmpPersistentState.thread,
				tmpPersistentState.thread?.posts ?? site.getThreadFromCatalogCache(newThread.identifier)?.posts ?? [],
				site
			);
		}
		final loadedReferencedThreads = await _loadReferencedThreads(newThread, cancelToken: cancelToken);
		_checkForNewGeneral();
		if (newThread != tmpPersistentState.thread) {
			await newThread.preinit();
			// The watcher or a stub load may have updated the shared thread
			// while references and spans were being loaded above.
			final latestThread = tmpPersistentState.thread;
			if (latestThread != null && !identical(latestThread, newThread)) {
				newThread.mergePosts(latestThread, latestThread.posts_, site);
			}
			tmpPersistentState.thread = newThread;
			if (persistentState == tmpPersistentState) {
				zone.addThread(newThread);
				if (firstLoad) shouldScroll = true;
				if (persistentState.autoTranslate) {
					// Translate new posts
					_ensureAllTranslated(newThread.postsToShow.toList(), interactive: false);
				}
			}
			await tmpPersistentState.save();
			_postUpdateCallbacks.add(() async {
				if (persistentState == tmpPersistentState && !blocked) {
					final lastItem = _listController.lastVisibleItem;
					if (lastItem != null) {
						tmpPersistentState.lastSeenPostId = max(tmpPersistentState.lastSeenPostId ?? 0, lastItem.id);
						tmpPersistentState.save();
					}
				}
			});
			_postUpdateCallbacks.add(() => _updateCached(onscreenOnly: false));
			if (settings.autoCacheAttachments) {
				_postUpdateCallbacks.add(() => _cacheAttachments(automatic: true));
			}
		}
		else if (firstLoad && tmpPersistentState == persistentState) {
			shouldScroll = true;
		}
		final highlightsChanged = _updateHighlightedPosts(restoring: false);
		if (firstLoad
				&& widget.initialPostId == null
				&& !(mounted && (context.read<PersistentBrowserTab?>()?.initialPostId.containsKey(widget.thread) ?? false))
		) {
			// Don't highlight the first-loaded posts, it looks bad to have everything highlighted
			for (final id in persistentState.unseenPostIds.data) {
				_highlightPosts[id] = _kHighlightZero;
			}
		}
		if (loadedReferencedThreads || highlightsChanged) {
			_listController.state?.forceRebuildId++; // To force widgets to re-build and re-compute [highlight]
		}
		// Don't show data if the thread switched
		_postUpdateCallbacks.add(() async {
			if (!mounted) return;
			// Trigger update of counts in case new post is drawn fully onscreen
			_listController.slowScrolls.didUpdate();
		});
		if (shouldScroll) {
			_scrollIfWarranted(const Duration(milliseconds: 500))
				.then((_) async {
					await _waitForProperListBuild();
					_runPostUpdateCallbacks();
				});
		}
		else {
			_waitForProperListBuild().then((_) => _runPostUpdateCallbacks());
		}
		_passedFirstLoad = true;
		setState(() {});
		return tmpPersistentState.thread ?? newThread;
	}

	void _runPostUpdateCallbacks() async {
		_firstSeenIndex = null;
		_lastSeenIndex = null;
		await WidgetsBinding.instance.endOfFrame;
		final tmp = _postUpdateCallbacks.toList();
		_postUpdateCallbacks.clear();
		for (final cb in tmp) {
			cb();
		}
		Future.microtask(_onSlowScroll);
	}

	Future<List<Post>> _updateWithStubItems(List<int> ids, {CancelToken? cancelToken}) async {
		final requestedThread = persistentState.thread;
		if (requestedThread == null) {
			throw Exception('Thread not loaded');
		}
		final site = context.read<ImageboardSite>();
		final newChildren = await site.getStubPosts(requestedThread, ids, priority: RequestPriority.interactive, cancelToken: cancelToken);
		final thread = persistentState.thread;
		if (thread == null || widget.thread != requestedThread.identifier || thread.identifier != requestedThread.identifier) {
			throw Exception('Thread changed');
		}
		final oldPosts = {
			for (final post in thread.posts_)
				post.id: post
		};
		if (_updateHighlightedPosts(restoring: false)) {
			_listController.state?.forceRebuildId++; // To force widgets to re-build and re-compute [highlight]
		}
		bool needToSave = false;
		// For Xenforo, we might find out the stub item is cross-thread later
		newChildren.removeWhere((c) {
			if (c.threadId != thread.id) {
				zone.insertCrossThreadPost(c);
				return true;
			}
			return false;
		});
		for (final p in newChildren) {
			if (!p.isStub && oldPosts[p.id]?.isStub != false) {
				needToSave |= persistentState.recordTreeLateArrival(p.id);
				if (!persistentState.youIds.contains(p.id)) {
					needToSave |= persistentState.unseenPostIds.data.add(p.id);
					_highlightPosts[p.id] = _kHighlightFull;
				}
			}
			else if (oldPosts[p.id]?.edited != p.edited) {
				needToSave |= persistentState.unseenPostIds.data.add(p.id);
				_highlightPosts[p.id] = _kHighlightFull;
			}
		}
		final anyNew = thread.mergePosts(null, newChildren, site);
		if (ids.length == 1 && !site.isPaged) {
			// Clear hasOmittedReplies in case it has only omitted shadowbanned replies
			thread.posts_.tryFirstWhere((p) => p.id == ids.single)?.hasOmittedReplies = false;
		}
		zone.addThread(thread);
		if (anyNew) {
			_firstSeenIndex = null;
			_lastSeenIndex = null;
			_updateHotPostIds();
		}
		if (anyNew) {
			persistentState.didMutateThread();
		}
		if (needToSave) {
			persistentState.save();
		}
		return thread.posts;
	}

	Future<void> _popOutReplyBox(ValueChanged<ReplyBoxState>? onInitState) async {
		final imageboard = context.read<Imageboard>();
		final theme = context.read<SavedTheme>();
		await showAdaptiveModalPopup(
			context: context,
			builder: (ctx) => ImageboardScope(
				imageboardKey: null,
				imageboard: imageboard,
				child: ChangeNotifierProvider<PostSpanZoneData>.value(
					value: zone,
					child: Padding(
						padding: MediaQuery.viewInsetsOf(ctx),
						child: Container(
							color: theme.backgroundColor,
							child: ReplyBox(
								board: widget.thread.boardKey,
								threadId: widget.thread.id,
								onInitState: onInitState,
								isArchived: persistentState.disableUpdates,
								initialDraft: persistentState.draft,
								onDraftChanged: (draft) async {
									persistentState.draft = draft;	
									await SchedulerBinding.instance.endOfFrame;
									_replyBoxKey.currentState?.draft = draft;
									runWhenIdle(const Duration(seconds: 3), persistentState.save);
								},
								onReplyPosted: (board, receipt) async {
									if (imageboard.site.supportsPushNotifications) {
										await promptForPushNotificationsIfNeeded(context);
									}
									if (!ctx.mounted) return;
									if (persistentState.lastSeenPostId == persistentState.thread?.posts_.last.id) {
										// If already at the bottom, pre-mark the created post as seen
										persistentState.lastSeenPostId = receipt.id;
										runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
									}
									_listController.update();
									Navigator.of(ctx).pop();
								},
								fullyExpanded: true
							)
						)
					)
				)
			)
		);
	}

	void _onTapPostId(int threadId, int id) {
		if ((context.read<MasterDetailLocation?>()?.isVeryConstrained ?? false) && _replyBoxKey.currentState?.show != true) {
			_popOutReplyBox((state) => state.onTapPostId(threadId, id));
		}
		else {
			_replyBoxKey.currentState?.onTapPostId(threadId, id);
		}
		setState(() {});
	}

	void _onQuoteText(String text, {required PostIdentifier? backlink}) {
		if ((context.read<MasterDetailLocation?>()?.isVeryConstrained ?? false) && _replyBoxKey.currentState?.show != true) {
			_popOutReplyBox((state) => state.onQuoteText(text, backlink: backlink));
		}
		else {
			_replyBoxKey.currentState?.onQuoteText(text, backlink: backlink);
		}
		setState(() {});
	}

	late final _replyBoxZone = ReplyBoxZone(
		onTapPostId: _onTapPostId,
		onQuoteText: _onQuoteText
	);

	VoidCallback? _makeOnDoubleTap(int postId) {
		if (!Settings.instance.doubleTapToHidePosts) {
			return null;
		}
		return () {
			final hiding = persistentState.getPostHiding(postId);
			persistentState.setPostHiding(postId, switch (hiding) {
				PostHidingState.hidden || PostHidingState.treeHidden => PostHidingState.shown,
				PostHidingState.shown || PostHidingState.none => PostHidingState.hidden
			});
			persistentState.save();
			setState(() {});
			if (context.mounted) {
				showUndoToast(
					context: context,
					message: 'Post ${switch (hiding) {
						PostHidingState.hidden || PostHidingState.treeHidden => 'unhidden',
						PostHidingState.shown || PostHidingState.none => 'hidden'
					}}',
					onUndo: () {
						persistentState.setPostHiding(postId, hiding);
						persistentState.save();
						setState(() {});
					}
				);
			}
		};
	}

	double _shouldHighlightPost(int id) {
		return _highlightPosts[id] ?? _kHighlightZero;
	}

	@override
	Widget build(BuildContext context) {
		_parentTab = context.watchIdentity<PersistentBrowserTab?>();
		final tabBoardKey = context.select<PersistentBrowserTab?, BoardKey?>((t) => t?.boardKey);
		final imageboard = context.watch<Imageboard>();
		final site = imageboard.site;
		final theme = context.watch<SavedTheme>();
		final isDetailPaneForSameBoard = (context.watch<MasterDetailLocation?>()?.isDetail ?? false) && tabBoardKey == widget.thread.boardKey;
		final titleText =
			(persistentState.thread?.title ?? site.getThreadFromCatalogCache(widget.thread)?.title)?.nonEmptyOrNull
			?? (persistentState.thread ?? site.getThreadFromCatalogCache(widget.thread))?.posts_.first.buildText().nonEmptyOrNull;
		String title;
		if (site.supportsMultipleBoards && !site.hasSharedIdSpace && !isDetailPaneForSameBoard) {
			if (titleText != null) {
				title = '${site.formatBoardName(widget.thread.board)} - $titleText';
			}
			else {
				title = '${site.formatBoardNameWithoutTrailingSlash(widget.thread.board)}/${widget.thread.id}';
			}
		}
		else {
			title = titleText ?? 'Thread ${widget.thread.id}';
		}
		if (persistentState.thread?.isDeleted ?? false) {
			title = '(Deleted) $title';
		}
		else if (persistentState.thread?.isArchived ?? false) {
			title = '(Archived) $title';
		}
		else if (persistentState.thread?.isLocked ?? false) {
			title = '(Locked) $title';
		}
		final watch = context.select<Persistence, ThreadWatch?>((_) => persistentState.threadWatch);
		final reverseIndicatorPosition = Settings.showListPositionIndicatorsOnLeftSetting.watch(context);
		final sortingMethod = context.select<Persistence, PostSortingMethod>((_) => persistentState.effectivePostSortingMethod);
		zone.postSortingMethods = [
			if (sortingMethod == PostSortingMethod.replyCount) (a, b) => b.replyCount.compareTo(a.replyCount)
			else if (site.useTree && !useTree) (a, b) => a.id.compareTo(b.id)
		];
		zone.style = useTree ? PostSpanZoneStyle.tree : PostSpanZoneStyle.linear;
		final treeModeInitiallyCollapseSecondLevelReplies = context.select<Persistence, bool>((s) => s.browserState.treeModeInitiallyCollapseSecondLevelReplies);
		final treeModeCollapsedPostsShowBody = context.select<Persistence, bool>((s) => s.browserState.treeModeCollapsedPostsShowBody);
		final treeModeRepliesToOPAreTopLevel = context.select<Persistence, bool>((s) => s.browserState.treeModeRepliesToOPAreTopLevel);
		final treeModeNewRepliesAreLinear = context.select<Persistence, bool>((s) => s.browserState.treeModeNewRepliesAreLinear);
		final settings = context.watch<Settings>();
		Duration? autoUpdateDuration = Duration(seconds: _foreground ? settings.currentThreadAutoUpdatePeriodSeconds : settings.backgroundThreadAutoUpdatePeriodSeconds);
		if (autoUpdateDuration.inDays > 1) {
			autoUpdateDuration = null;
		}
		final bestEffortThread = persistentState.thread ?? site.getThreadFromCatalogCache(persistentState.identifier);
		final variant = persistentState.variant ?? bestEffortThread?.suggestedVariant;
		return PopScope(
			canPop: !(_replyBoxKey.currentState?.show ?? false),
			onPopInvokedWithResult: (didPop, result) async {
				if (!didPop) {
					_replyBoxKey.currentState?.hideReplyBox();
					setState(() {});
				}
			},
			child: FilterZone(
				filter: persistentState.metaFilter,
				child: FilterZone(
					filter: persistentState.threadFilter,
					child: MultiProvider(
						providers: [
							Provider.value(value: _replyBoxZone),
							ChangeNotifierProvider<PostSpanZoneData>.value(value: zone)
						],
						child: AdaptiveScaffold(
							resizeToAvoidBottomInset: false,
							bar: AdaptiveBar(
								title: GestureDetector(
									onTap: () {
										alert(context, 'Thread title', title, actions: {
											if (_parentTab?.board?.toLowerCase() != widget.thread.board.toLowerCase())
												'Open ${site.formatBoardName(widget.thread.board)}': () => context.read<ChanTabs>().goToPost(
													imageboardKey: imageboard.key,
													board: widget.thread.board,
													threadId: null,
													openNewTabIfNeeded: true
												)
										});
									},
									child: Padding(
										padding: const EdgeInsets.only(top: 8, bottom: 8),
										child: Row(
											mainAxisAlignment: isDetailPaneForSameBoard ? MainAxisAlignment.start : MainAxisAlignment.center,
											mainAxisSize: isDetailPaneForSameBoard ? MainAxisSize.max : MainAxisSize.min,
											children: [
												if (persistentState.incognito) const Padding(
													padding: EdgeInsets.only(right: 6),
													child: Icon(CupertinoIcons.eyeglasses)
												),
												if (ImageboardRegistry.instance.count > 1 && !isDetailPaneForSameBoard) Padding(
													padding: const EdgeInsets.only(right: 6),
													child: ImageboardIcon(
														boardName: widget.thread.board
													)
												),
												if (bestEffortThread?.isNsfw ?? false) const Padding(
													padding: EdgeInsets.only(right: 6),
													child: NSFWLabel()
												),
												Flexible(
													child: AutoSizeText(
														title,
														minFontSize: 17,
														maxLines: 1,
														overflow: TextOverflow.ellipsis,
													)
												)
											]
										)
									)
								),
								actions: [
									GestureDetector(
										onLongPress: () => _tapWatchButton(long: true),
										child: AdaptiveIconButton(
											onPressed: () => _tapWatchButton(long: false),
											icon: Icon(watch == null ? CupertinoIcons.bell : CupertinoIcons.bell_fill)
										)
									),
									if (!(persistentState.showInHistory ?? false)) AdaptiveIconButton(
										onPressed: () {
											lightHapticFeedback();
											persistentState.showInHistory = true;
											showToast(
												context: context,
												message: 'Thread restored to history',
												icon: CupertinoIcons.archivebox
											);
											persistentState.save();
											setState(() {});
										},
										icon: const Icon(CupertinoIcons.eye_slash)
									)
									else GestureDetector(
										onLongPress: () {
											lightHapticFeedback();
											persistentState.savedTime = null;
											persistentState.showInHistory = false;
											showToast(
												context: context,
												message: 'Thread hidden from history',
												icon: CupertinoIcons.eye_slash
											);
											persistentState.save();
											setState(() {});
										},
										child: AdaptiveIconButton(
											onPressed: persistentState.incognito ? null : () {
												lightHapticFeedback();
												if (persistentState.savedTime != null) {
													persistentState.savedTime = null;
												}
												else {
													persistentState.savedTime = DateTime.now();
												}
												persistentState.thread ??= persistentState.imageboard?.site.getThreadFromCatalogCache(persistentState.identifier);
												persistentState.save();
												if (persistentState.savedTime != null) {
													// Move already-cached attachments to permanent storage
													_cacheAttachmentsPermanently();
												}
												setState(() {});
											},
											icon: Icon(persistentState.incognito ?
																		CupertinoIcons.eye_slash :
																		persistentState.savedTime == null ?
																			Adaptive.icons.bookmark :
																			Adaptive.icons.bookmarkFilled)
										)
									),
									if (site.threadVariants.isNotEmpty) AdaptiveIconButton(
										padding: EdgeInsets.zero,
										icon: (variant != null && variant != site.threadVariants.tryFirst) ? FittedBox(
											fit: BoxFit.contain,
											child: SizedBox(
												width: 40,
												height: 40,
												child: Stack(
													children: [
														Align(
															alignment: Alignment.bottomRight,
															child: Icon(variant.icon)
														),
														const Align(
															alignment: Alignment.topLeft,
															child: Icon(CupertinoIcons.sort_down)
														)
													]
												)
											)
										) : const Icon(CupertinoIcons.sort_down),
										onPressed: () async {
											final choice = await showAdaptiveModalPopup<ThreadVariant>(
												useRootNavigator: false,
												context: context,
												builder: (context) => AdaptiveActionSheet(
													title: const Text('Thread Sorting'),
													actions: site.threadVariants.map((variant) => AdaptiveActionSheetAction(
														child: Row(
															children: [
																SizedBox(
																	width: 40,
																	child: Center(
																		child: Icon(variant.icon),
																	)
																),
																Expanded(
																	child: Text(
																		variant.name,
																		textAlign: TextAlign.left,
																		style: variant == (persistentState.variant ?? bestEffortThread?.suggestedVariant ?? site.threadVariants.first) ? CommonTextStyles.bold : null
																	)
																)
															]
														),
														onPressed: () {
															Navigator.of(context).pop(variant);
														}
													)).toList(),
													cancelButton: AdaptiveActionSheetAction(
														child: const Text('Cancel'),
														onPressed: () => Navigator.of(context).pop()
													)
												)
											);
											if (choice != null && mounted) {
												persistentState.variant = choice;
												persistentState.save();
												setState(() {});
												await Future.delayed(const Duration(milliseconds: 30));
												await _listController.blockAndUpdate();
												setState(() {});
											}
										}
									),
									Builder(
										builder: (context) => AdaptiveIconButton(
											key: _shareButtonKey,
											icon: Icon(Adaptive.icons.share),
											onPressed: () async {
												final openInNewTabZone = context.read<OpenInNewTabZone?>();
												await shareOne(
													context: context,
													text: site.getWebUrl(
														board: widget.thread.board,
														threadId: widget.thread.id,
														archiveName: archiveNameForUrl
													),
													type: "text",
													sharePositionOrigin: _shareButtonKey.currentContext?.globalSemanticBounds,
													additionalOptions: {
														if (openInNewTabZone != null) 'Open in new tab': () => openInNewTabZone.onWantOpenThreadInNewTab(context.read<Imageboard>().key, widget.thread),
														'Share as image': () async {
															try {
																final file = await modalLoad(context, 'Rendering...', (c) => sharePostsAsImage(context: context, primaryPostId: widget.thread.id, style: const ShareablePostsStyle(
																	expandPrimaryImage: true,
																	width: 400
																)));
																if (context.mounted) {
																	shareOne(
																		context: context,
																		text: file.path,
																		type: 'file',
																		sharePositionOrigin: null
																	);
																}
															}
															catch (e, st) {
																Future.error(e, st); // Report to crashlytics
																if (context.mounted) {
																	alertError(context, e, st);
																}
															}
														}
													}
												);
											}
										)
									),
									if (!settings.replyButtonAtBottom && site.supportsPosting) NotifyingIcon(
										sideBySide: true,
										sideBySideRightPadding: settings.materialStyle ? 16 : 0,
										primaryCount: MappingValueListenable(
											parent: Outbox.instance,
											mapper: (o) =>
												o.queuedPostsFor(persistentState.imageboardKey, widget.thread.boardKey, widget.thread.id).where((e) => e.state.isSubmittable).length
										),
										secondaryCount: MappingValueListenable(
											parent: Outbox.instance,
											mapper: (o) => o.submittableCount - o.queuedPostsFor(persistentState.imageboardKey, widget.thread.boardKey, widget.thread.id).where((e) => e.state.isSubmittable).length
										),
										icon: Opacity(
											opacity: persistentState.disableUpdates ? 0.5 : 1,
											child: AdaptiveIconButton(
												onPressed: () {
													if ((context.read<MasterDetailLocation?>()?.isVeryConstrained ?? false) && _replyBoxKey.currentState?.show != true) {
														_popOutReplyBox(null);
													}
													else {
														_replyBoxKey.currentState?.toggleReplyBox();
													}
													setState(() {});
												},
												icon: (_replyBoxKey.currentState?.show ?? false) ? const Icon(CupertinoIcons.arrowshape_turn_up_left_fill) : const Icon(CupertinoIcons.reply)
											)
										)
									)
								]
							),
							body: ReplyBoxLayout(
								body: Shortcuts(
									shortcuts: {
										ConditionalShortcut(
											parent: LogicalKeySet(LogicalKeyboardKey.keyG),
											condition: () => !(_listController.state?.searchHasFocus ?? false)
										): const OpenGalleryIntent()
									},
									child: Actions(
										actions: {
											OpenGalleryIntent: CallbackAction<OpenGalleryIntent>(
												onInvoke: (i) {
													_showGalleryFromNextImage();
													return null;
												}
											)
										},
										child: Focus(
											autofocus: true,
											child: WeakNavigator(
												key: _weakNavigatorKey,
												child: Stack(
													fit: StackFit.expand,
													children: [
														Visibility(
															visible: blocked,
															child: Center(
																child: Column(
																	mainAxisSize: MainAxisSize.min,
																	children: [
																		const CircularProgressIndicator.adaptive(),
																		AnimatedBuilder(
																			animation: _listController,
																			builder: (context, _) => ValueListenableBuilder(
																				valueListenable: _listController.updatingNow,
																				builder: (context, pair, _) {
																					if (pair == null) {
																						return const SizedBox.shrink();
																					}
																					return HiddenCancelButton(
																						cancelToken: pair.cancelToken,
																						icon: const Text('Cancel'),
																						alignment: Alignment.topCenter
																					);
																				}
																			)
																		)
																	]
																)
															)
														),
														Visibility.maintain(
															visible: !blocked,
															child: RefreshableList<Post>(
																onUpdateHapticFeedback: _onUpdateHapticFeedback,
																filterableAdapter: (p) => p.isThread ? switch (persistentState.thread) {
																	Thread t => (imageboard.key, t),
																	null => (imageboard.key, p)
																} : (imageboard.key, p),
																initialFilter: widget.initialSearch,
																onFilterChanged: (filter) {
																	_searching = filter != null;
																	setState(() {});
																},
																key: _listKey,
																sortMethods: zone.postSortingMethods,
																id: '/${widget.thread.board}/${widget.thread.id}${persistentState.variant?.dataId ?? ''}',
																disableUpdates: persistentState.disableUpdates && !(_highlightPosts.isNotEmpty || persistentState.treeBatchOverrides.any((batch) => batch.data.isNotEmpty) || switch ((persistentState.treeBatchBoundaries, persistentState.thread?.posts_)) {
																	(List<int> boundaries, List<Post> posts) when boundaries.isNotEmpty => boundaries.first < posts.fold(0, (m, p) => max(m, p.id)),
																	_ => false
																}),
																autoUpdateDuration: persistentState.disableUpdates ? null : autoUpdateDuration,
																initialList: persistentState.thread?.postsToShow.toList()
																								?? (
																									(
																										site.isPaged
																											|| widget.initialPostId != null
																											|| (context.read<PersistentBrowserTab?>()?.initialPostId.containsKey(widget.thread) ?? false)
																									) ? null
																										: site.getThreadFromCatalogCache(widget.thread)?.posts_.sublist(0, 1)
																								),
																useTree: useTree,
																useAllDummies: _useAllDummies,
																treeAdapter: RefreshableTreeAdapter(
																	getId: (p) => p.id,
																	getParentIds: (p) => p.repliedToIds,
																	getIsStub: (p) => p.isStub,
																	getIsPageStub: (p) => p.isPageStub,
																	isPaged: site.isPaged,
																	getHasOmittedReplies: (p) => p.hasOmittedReplies,
																	updateWithStubItems: (_, ids, cancelToken) => _updateWithStubItems(ids, cancelToken: cancelToken),
																	opId: widget.thread.id,
																	wrapTreeChild: (child, parentIds) {
																		PostSpanZoneData childZone = zone;
																		for (final id in parentIds) {
																			childZone = childZone.childZoneFor(id, style: PostSpanZoneStyle.tree);
																		}
																		return ChangeNotifierProvider.value(
																			value: childZone,
																			child: child
																		);
																	},
																	estimateHeight: (post, List<int> parentIds, width) {
																		final characterSize = CharacterSize.of(context);
																		final maxWidth = width - 16;
																		final charactersPerLine = (maxWidth / characterSize.width).lazyCeil();
																		PostSpanZoneData? childZone = zone;
																		for (int id in parentIds) {
																			childZone = childZone?.peekChildZoneFor(id, style: PostSpanZoneStyle.tree);
																		}
																		childZone = childZone?.peekChildZoneFor(post.id);
																		Size? postInject;
																		int replyCount = 0;
																		for (final id in post.replyIds) {
																			final post = zone.findPost(id);
																			if (post != null && persistentState.shouldShowPost(post)) {
																				replyCount++;
																			}
																		}
																		if (replyCount > 0) {
																			postInject = Size((4 + replyCount.numberOfDigitsLinear) * 8, characterSize.height);
																		}
																		// TODO: FloatingPlaceholder
																		double smallImageWidth = 0;
																		double largeImageHeight = 0;
																		double smallImageHeight = 0;
																		if (post.attachments_.isNotEmpty) {
																			if (settings.centeredPostThumbnailSize case final size?) {
																				for (final attachment in post.attachments_) {
																					largeImageHeight += 24; // padding
																					if (Settings.instance.squareThumbnails || attachment.aspectRatio <= 1) {
																						largeImageHeight += size;
																					}
																					else {
																						// shrinkHeight
																						largeImageHeight += size / attachment.aspectRatio;
																					}
																				}
																			}
																			else {
																				smallImageWidth = settings.thumbnailSize + 8;
																				smallImageHeight = 16;
																				for (final attachment in post.attachments_) {
																					smallImageHeight += 8; // padding
																					if (Settings.instance.squareThumbnails || attachment.aspectRatio <= 1) {
																						smallImageHeight += max(75, settings.thumbnailSize);
																					}
																					else {
																						// shrinkHeight
																						smallImageHeight += max(75, settings.thumbnailSize / attachment.aspectRatio);
																					}
																				}
																				smallImageHeight -= 8; // padding is between images
																			}
																		}
																		else if (post.attachmentDeleted) {
																			smallImageWidth = 75;
																			smallImageHeight = 75;
																		}
																		final textHeight = post.span.estimateHeight(post, childZone, characterSize, maxWidth - smallImageWidth, postInject: postInject);
																		int metadataLines = 1;
																		if (post.attachments_.any((a) => a.filename.length > (charactersPerLine * 0.4))) {
																			metadataLines++;
																		}
																		if (post.id == persistentState.id) {
																			final title = persistentState.thread?.title ?? '';
																			if (title.isNotEmpty) {
																				metadataLines += (title.length / charactersPerLine).ceil();
																			}
																		}
																		if (post.isDeleted && post.text.isEmpty) {
																			metadataLines--;
																		}
																		if (settings.mouseSettings.supportMouse) {
																			final len = post.replyIds.fold(0, (s, id) => s + id.numberOfDigits + 2);
																			final additionalLines = len / charactersPerLine;
																			if (additionalLines > 0.3) {
																				metadataLines += additionalLines.ceil();
																			}
																		}
																		final metadataHeight = metadataLines * characterSize.height;
																		return max(52, max(textHeight + 20, smallImageHeight) + 8 + metadataHeight + largeImageHeight);
																	},
																	initiallyCollapseSecondLevelReplies: treeModeInitiallyCollapseSecondLevelReplies,
																	collapsedItemsShowBody: treeModeCollapsedPostsShowBody,
																	repliesToOPAreTopLevel: treeModeRepliesToOPAreTopLevel,
																	newRepliesAreLinear: treeModeNewRepliesAreLinear,
																	initialTreeBatchBoundaries: persistentState.treeBatchBoundaries,
																	getTreeBatchOverrides: () => persistentState.treeBatchOverrides.map((batch) => batch.data),
																	onTreeBatchBoundariesChanged: (newBoundaries, treeBatchOverrides) {
																		persistentState.treeBatchBoundaries = newBoundaries;
																		persistentState.treeBatchOverrides = [
																			for (final ids in treeBatchOverrides) EfficientlyStoredIntSet(ids)
																		];
																		final acceptedPosts = _listController.state?.originalList;
																		if (treeModeNewRepliesAreLinear && acceptedPosts != null) {
																			// A boundary can advance before watcher arrivals reach the
																			// list. Keep those missing/stub -> body arrivals in the open batch.
																			final oldPosts = {for (final post in acceptedPosts) post.id: post};
																			for (final post in persistentState.thread?.postsToShow ?? const <Post>[]) {
																				if (!post.isStub && oldPosts[post.id]?.isStub != false) {
																					persistentState.recordTreeLateArrival(post.id);
																				}
																			}
																		}
																		runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
																	},
																	initialCollapsedItems: persistentState.collapsedItems,
																	initialPrimarySubtreeParents: persistentState.primarySubtreeParents,
																	onCollapsedItemsChanged: (newCollapsedItems, newPrimarySubtreeParents) {
																		Future.microtask(() {
																			if (!mounted) {
																				return;
																			}
																			for (final item in _listController.items) {
																				if (
																					// It was initially not highlighted to avoid whole thread highlighted
																					_highlightPosts[item.id] == _kHighlightZero &&
																					// It was collapsed without being seen
																					persistentState.unseenPostIds.data.contains(item.id) &&
																					_listController.isItemHidden(item).isCollapsed
																				) {
																					_highlightPosts[item.id] = _kHighlightPartial;
																				}
																				else if (
																					// It was highlighted already
																					(_highlightPosts[item.id] ?? _kHighlightZero) > _kHighlightZero &&
																					// It was collapsed after being seen
																					!persistentState.unseenPostIds.data.contains(item.id) &&
																					_listController.isItemHidden(item).isCollapsed
																				) {
																					_highlightPosts.remove(item.id);
																				}
																			}
																		});
																		_firstSeenIndex = null;
																		_lastSeenIndex = null;
																		persistentState.collapsedItems = newCollapsedItems.toList();
																		persistentState.primarySubtreeParents = newPrimarySubtreeParents;
																		runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
																	}
																),
																footer: Container(
																	padding: const EdgeInsets.all(16),
																	child: (persistentState.thread == null) ? null : Opacity(
																		opacity: persistentState.thread?.isArchived == true ? 0.5 : 1,
																		child: Row(
																			children: [
																				const Spacer(),
																				const Icon(CupertinoIcons.reply, applyTextScaling: true),
																				const SizedBox(width: 8),
																				_limitCounter(persistentState.thread!.replyCount, context.read<Persistence>().getBoard(widget.thread.board).threadCommentLimit),
																				const Spacer(),
																				Icon(Adaptive.icons.photo, applyTextScaling: true),
																				const SizedBox(width: 8),
																				_limitCounter(persistentState.thread!.imageCount, context.read<Persistence>().getBoard(widget.thread.board).threadImageLimit),
																				const Spacer(),
																				if (persistentState.thread!.uniqueIPCount != null) ...[
																					const Icon(CupertinoIcons.person, applyTextScaling: true),
																					const SizedBox(width: 8),
																					Text('${persistentState.thread!.uniqueIPCount}'),
																					const Spacer(),
																				],
																				if (persistentState.thread!.currentPage != null) ...[
																					const Icon(CupertinoIcons.doc, applyTextScaling: true),
																					const SizedBox(width: 8),
																					_limitCounter(persistentState.thread!.currentPage!, context.read<Persistence>().getBoard(widget.thread.board).pageCount),
																					const Spacer()
																				],
																				if (persistentState.thread!.isArchived || persistentState.thread!.isDeleted || persistentState.thread!.archiveName != null) ...[
																					GestureDetector(
																						behavior: HitTestBehavior.opaque,
																						onTap: _switchToLive,
																						child: Row(
																							children: [
																								if (persistentState.thread!.isDeleted) const Padding(
																									padding: EdgeInsets.only(right: 8),
																									child: Icon(CupertinoIcons.trash, applyTextScaling: true)
																						 		)
																								else if (persistentState.thread!.isArchived) const Padding(
																									padding: EdgeInsets.only(right: 8),
																									child: Icon(CupertinoIcons.archivebox, applyTextScaling: true)
																						 		),
																								Text(persistentState.thread!.archiveName ?? (persistentState.thread!.isDeleted ? 'Deleted' : 'Archived'))
																							]
																						)
																					),
																					const Spacer()
																				]
																			]
																		)
																	)
																),
																remedies: {
																	if (site.archives.isNotEmpty) ThreadNotFoundException: ('Try archive', () async {
																		_archiveToLoad = '';
																		await persistentState.save();
																	})
																},
																listUpdater: (options) async {
																	if (persistentState.disableUpdates && _listController.state?.originalList != null) {
																		if (options.source.manual) {
																			// This is just to clear highlighted posts / resort tree on archived threads
																			_highlightPosts.clear();
																			_listController.state?.forceRebuildId++; // To force widgets to re-build and re-compute [highlight]
																			Future.microtask(() => setState(() {}));
																			// Keep the refresh indicator visible on archived threads.
																			await Future.delayed(const Duration(milliseconds: 650));
																		}
																		return null;
																	}
																	return (await _getUpdatedThread(options.cancelToken)).postsToShow.toList();
																},
																controller: _listController,
																itemBuilder: (context, post, options) {
																	return AnimatedBuilder(
																		animation: _glowingPostsAnimation,
																		builder: (context, child) {
																			return TweenAnimationBuilder<double>(
																				tween: Tween(begin: 0, end: _glowingPostId == post.id ? 0.2 : 0),
																				duration: const Duration(milliseconds: 350),
																				child: child,
																				builder: (context, factor, child) => NullableColorFiltered(
																					colorFilter: factor == 0 ? null : ui.ColorFilter.mode(
																						theme.secondaryColor.withValues(alpha: factor),
																						BlendMode.srcOver
																					),
																					child: child
																				)
																			);
																		},
																		child: PostRow(
																			post: post,
																			onThumbnailTap: (attachment) {
																				_showGallery(initialAttachment: attachment);
																			},
																			hideThumbnails: options.hideThumbnails,
																			knownTreeChildCount: options.knownTreeChildCount,
																			highlightReplyCount: settings.showHotPostsInScrollbar && !site.supportsPostUpvotes ? _hotPostIds.contains(post.id) : false,
																			baseOptions: PostSpanRenderOptions(
																				highlightPatterns: options.highlightPatterns
																			),
																			highlight: _shouldHighlightPost(post.id),
																			onTap: options.queryPattern != null ? () async {
																				_listController.closeSearch();
																				await Future.delayed(const Duration(milliseconds: 250));
																				await _listController.animateTo((val) => val.id == post.id);
																				await _glowPost(post.id);
																			} : null,
																			onDoubleTap: _makeOnDoubleTap(post.id)
																		)
																	);
																},
																collapsedItemBuilder: ({
																	required BuildContext context,
																	required Post? value,
																	required Set<int> collapsedChildIds,
																	required bool loading,
																	required bool showBody,
																	required List<int>? stubChildIds,
																	required bool dim,
																	required bool showChildCount
																}) {
																	if ((value?.id ?? 0).isNegative) {
																		final summary = Row(
																			mainAxisAlignment: MainAxisAlignment.center,
																			children: [
																				const Icon(CupertinoIcons.doc, applyTextScaling: true),
																				const SizedBox(width: 8),
																				Flexible(
																					child: Text(
																						'Page ${value?.id.abs()}',
																						textAlign: TextAlign.center
																					)
																				),
																				const SizedBox(width: 8),
																				const Icon(CupertinoIcons.arrow_up_down, applyTextScaling: true)
																			]
																		);
																		return dim ? Opacity(opacity: 0.5, child: summary) : summary;
																	}
																	final newCount = collapsedChildIds.where((id) => (_highlightPosts[id] ?? _kHighlightZero) > _kHighlightZero).length;
																	final unseenCount = collapsedChildIds.where(persistentState.unseenPostIds.data.contains).length;
																	final isDeletedStub = value != null && value.isDeleted && value.text.isEmpty && value.attachments.isEmpty;
																	if (showBody && value != null) {
																		final style = TextStyle(
																			color: theme.secondaryColor,
																			fontWeight: FontWeight.bold,
																			fontVariations: CommonFontVariations.bold
																		);
																		return Builder(
																			builder: (context) => PostRow(
																				post: value,
																				onTap: context.read<DefaultOnTapCallback?>()?.onTap,
																				showReplyCount: showChildCount,
																				dim: isDeletedStub || dim,
																				highlight: _shouldHighlightPost(value.id),
																				onThumbnailTap: (attachment) {
																					_showGallery(initialAttachment: attachment);
																				},
																				overrideReplyCount: Row(
																					mainAxisSize: MainAxisSize.min,
																					children: [
																						RotatedBox(
																							quarterTurns: 1,
																							child: Icon(CupertinoIcons.chevron_right_2, size: 14, color: theme.secondaryColor, applyTextScaling: true)
																						),
																						if (collapsedChildIds.isNotEmpty) Text(
																							' ${collapsedChildIds.length}${collapsedChildIds.contains(-1) ? '+' : ''}',
																							style: style
																						),
																						if (unseenCount > 0) Text(
																							' ($unseenCount unseen)',
																							style: style
																						)
																						else if (newCount > 0) Text(
																							' ($newCount new)',
																							style: style
																						)
																					]
																				)
																			)
																		);
																	}
																	const style = TextStyle(fontSize: 16);
																	final summary = IgnorePointer(
																		child: Container(
																			width: double.infinity,
																			padding: const EdgeInsets.all(8),
																			// A loading row can briefly outlive the stubs it represents.
																			color: switch (([
																				if (value != null) value.id,
																				...(stubChildIds ?? <int>[]).where((id) => zone.findPost(id)?.isStub != false)
																			]).fold(0.0, (t, i) => max(t, _shouldHighlightPost(i)))) {
																				0.0 => null,
																				double x => theme.primaryColorWithBrightness(0.1 * x)
																			},
																			child: Row(
																				children: [
																					if (value != null) Expanded(
																						child: Padding(
																							padding: const EdgeInsets.only(right: 8),
																							child: Text.rich(
																								buildPostInfoRow(
																									post: value,
																									isYourPost: persistentState.youIds.contains(value.id),
																									settings: settings,
																									theme: theme,
																									context: context,
																									zone: zone
																								)
																							)
																						)
																					)
																					else const Spacer(),
																					if (loading) ...[
																						SizedBox(
																							width: 18,
																							height: 18,
																							child: Transform.scale(
																								scale: 0.9,
																								child: const CircularProgressIndicator.adaptive()
																							)
																						),
																						const Text(' ', style: style)
																					],
																					if (collapsedChildIds.isNotEmpty) Text(
																						'${collapsedChildIds.length}${collapsedChildIds.contains(-1) ? '+' : ''} ',
																						style: style
																					),
																					if (value != null)
																						if (unseenCount > 0) Text(
																							collapsedChildIds.length == unseenCount ? ' unseen ' : '($unseenCount unseen) ',
																							style: style
																						)
																						else if (newCount > 0) Text(
																							collapsedChildIds.length == newCount ? ' new ' : '($newCount new) ',
																							style: style
																						),
																					const Icon(CupertinoIcons.chevron_down, size: 18, applyTextScaling: true)
																				]
																			)
																		)
																	);
																	return dim ? Opacity(opacity: 0.5, child: summary) : summary;
																},
																filterHint: 'Search in thread',
																injectBelowScrollbar: settings.showYousInScrollbar ? Positioned(
																	right: 0,
																	top: 0,
																	bottom: 0,
																	child: SafeArea(
																		child: _ThreadScrollbar(
																			persistentState: persistentState,
																			listController: _listController,
																			hotPostIds: settings.showHotPostsInScrollbar ? _hotPostIds : const {},
																			highlightedPostIds: {
																				for (final i in _listController.items)
																					if (i.highlighted case final highlighted?)
																						i.id: highlighted
																			}
																		)
																	)
																) : null
															)
														),
														Visibility.maintain(
															visible: !blocked,
															child: SafeArea(
																child: Align(
																	alignment: reverseIndicatorPosition ? Alignment.bottomLeft : Alignment.bottomRight,
																	child: _ThreadPositionIndicator(
																		key: _indicatorKey,
																		reversed: reverseIndicatorPosition,
																		persistentState: persistentState,
																		thread: persistentState.thread,
																		threadIdentifier: widget.thread,
																		listController: _listController,
																		zone: zone,
																		replyBoxZone: _replyBoxZone,
																		useTree: useTree,
																		highlightPosts: _highlightPosts,
																		glowPost: _glowPost,
																		searching: _searching,
																		passedFirstLoad: _passedFirstLoad,
																		blocked: blocked,
																		boardSemanticId: widget.boardSemanticId,
																		forceThreadRebuild: () {
																			_firstSeenIndex = null;
																			_lastSeenIndex = null;
																			setState(() {});
																		},
																		resetLayoutIndexes: () {
																			_firstSeenIndex = null;
																			_lastSeenIndex = null;
																		},
																		developerModeButtons: [
																			[('Override last-seen', const Icon(CupertinoIcons.arrow_up_down, applyTextScaling: true), () {
																				final allIds = (persistentState.thread?.posts_.map((i) => i.id) ?? _listController.items.map((i) => i.id));
																				final id = _listController.lastVisibleItem?.id;
																				if (id != null) {
																					if (useTree) {
																						// Something arbitrary
																						final x = allIds.toList()..shuffle();
																						persistentState.unseenPostIds.data.addAll(x.take(x.length ~/ 2));
																					}
																					else {
																						persistentState.unseenPostIds.data.addAll(allIds.where((x) => x > id));
																					}
																					persistentState.lastSeenPostId = id;
																					persistentState.save();
																					_indicatorKey.currentState?._updateCounts();
																					setState(() {});
																				}
																			})]
																		],
																		cachedAttachments: _cached,
																		attachmentsCachingQueue: _cachingQueue,
																		startCaching: () => _cacheAttachments(automatic: false),
																		openGalleryGrid: () => _showGalleryFromNextImage(initiallyShowGrid: true),
																		suggestedThread: _suggestedNewGeneral == null ? null : (
																			label: _suggestedNewGeneral?.$2 ?? '',
																			onAccept: () {
																				widget.onWantChangeThread?.call(_suggestedNewGeneral!.$1);
																			},
																			onReject: () {
																				setState(() {
																					_rejectedNewGeneralSuggestion = _suggestedNewGeneral?.$1;
																					_suggestedNewGeneral = null;
																				});
																			}
																		),
																		replyBoxKey: _replyBoxKey,
																		popOutReplyBox: _popOutReplyBox,
																		ensureAllTranslated: _ensureAllTranslated,
																		ensureAllTranslatedError: _ensureAllTranslatedError,
																		resetEnsureAllTranslatedError: () => setState(() {
																			_ensureAllTranslatedError = null;
																		}),
																		archiveToLoad: _archiveToLoad,
																		loadFromArchive: loadFromArchive
																	)
																)
															)
														)
													]
												)
											)
										)
									)
								),
								replyBox: site.supportsPosting ? RepaintBoundary(
									child: ReplyBox(
										key: _replyBoxKey,
										board: widget.thread.boardKey,
										threadId: widget.thread.id,
										isArchived: persistentState.disableUpdates,
										initialDraft: persistentState.draft,
										onDraftChanged: (draft) {
											persistentState.draft = draft;
											runWhenIdle(const Duration(seconds: 3), persistentState.save);
										},
										onReplyPosted: (board, receipt) async {
											if (site.supportsPushNotifications) {
												await promptForPushNotificationsIfNeeded(context);
											}
											if (persistentState.lastSeenPostId == persistentState.thread?.posts_.last.id) {
												// If already at the bottom, pre-mark the created post as seen
												persistentState.lastSeenPostId = receipt.id;
												runWhenIdle(const Duration(milliseconds: 500), persistentState.save);
											}
											_listController.update();
										},
										onVisibilityChanged: () {
											setState(() {});
											_indicatorKey.currentState?.setState(() {});
										}
									)
								) : const SizedBox.shrink()
							)
						)
					)
				)
			)
		);
	}

	@override
	void dispose() {
		super.dispose();
		_threadStateListenable?.removeListener(_onThreadStateListenableUpdate);
		_listController.dispose();
		if (_parentTab?.threadPageState == this) {
			_parentTab?.threadPageState = null;
		}
		if (_foreground) {
			setHandoffUrl(null);
		}
		zone.dispose();
		_cachingQueue.clear();
		_glowingPostsAnimation.dispose();
		_cacheSubscription.cancel();
	}
}

typedef SuggestedNewThread = ({String label, VoidCallback onAccept, VoidCallback onReject});

class _ThreadPositionIndicator extends StatefulWidget {
	final PersistentThreadState persistentState;
	final Thread? thread;
	final ThreadIdentifier threadIdentifier;
	final RefreshableListController<Post> listController;
	final PostSpanZoneData zone;
	final ReplyBoxZone replyBoxZone;
	final bool reversed;
	final bool useTree;
	final Map<int, double> highlightPosts;
	final ValueChanged<int> glowPost;
	final bool searching;
	final bool passedFirstLoad;
	final bool blocked;
	final int boardSemanticId;
	final List<List<(String, Widget, VoidCallback)>> developerModeButtons;
	final Map<Attachment, _AttachmentCachingStatus> cachedAttachments;
	final List<Attachment> attachmentsCachingQueue;
	final VoidCallback startCaching;
	final VoidCallback openGalleryGrid;
	final SuggestedNewThread? suggestedThread;
	final GlobalKey<ReplyBoxState> replyBoxKey;
	final VoidCallback forceThreadRebuild;
	final VoidCallback resetLayoutIndexes;
	final Future<void> Function(ValueChanged<ReplyBoxState>? onInitState) popOutReplyBox;
	final Future<void> Function(List<Post>, {required bool interactive}) ensureAllTranslated;
	final (Object, StackTrace)? ensureAllTranslatedError;
	final VoidCallback resetEnsureAllTranslatedError;
	final String? archiveToLoad;
	final ValueChanged<String?> loadFromArchive;
	
	const _ThreadPositionIndicator({
		required this.persistentState,
		required this.thread,
		required this.threadIdentifier,
		required this.listController,
		required this.zone,
		required this.replyBoxZone,
		this.reversed = false,
		required this.useTree,
		required this.highlightPosts,
		required this.glowPost,
		required this.searching,
		required this.passedFirstLoad,
		required this.blocked,
		required this.boardSemanticId,
		required this.cachedAttachments,
		required this.attachmentsCachingQueue,
		required this.startCaching,
		required this.openGalleryGrid,
		required this.suggestedThread,
		required this.replyBoxKey,
		required this.forceThreadRebuild,
		required this.resetLayoutIndexes,
		required this.popOutReplyBox,
		required this.ensureAllTranslated,
		required this.ensureAllTranslatedError,
		required this.resetEnsureAllTranslatedError,
		required this.archiveToLoad,
		required this.loadFromArchive,
		this.developerModeButtons = const [],
		Key? key
	}) : super(key: key);

	@override
	createState() => _ThreadPositionIndicatorState();
}

class _ThreadPositionIndicatorState extends State<_ThreadPositionIndicator> with SingleTickerProviderStateMixin {
	List<Post>? _filteredPosts;
	List<RefreshableListItem<Post>>? _filteredItems;
	Set<int> _youIds = {};
	int _redCountAbove = 0;
	int _redCountBelow = 0;
	int _whiteCountAbove = 0;
	int _whiteCountBelow = 0;
	int _greyCount = 0;
	Timer? _waitForRebuildTimer;
	late final AnimationController _buttonsAnimationController;
	late final Animation<double> _buttonsAnimation;
	int _lastListControllerItemsLength = 0;
	int _lastFirstVisibleIndex = -1;
	int _lastLastVisibleIndex = -1;
	int _lastItemsLength = 0;
	final _animatedPaddingKey = GlobalKey(debugLabel: '_ThreadPositionIndicatorState._animatedPaddingKey');
	late final ScrollController _menuScrollController;
	ValueNotifier<({String id, Future<void> future, CancelToken cancelToken})?>? _lastUpdatingNow;
	late bool _useCatalogCache;
	Filter? _lastFilter;
	bool _skipNextSwipe = false;
	Object? _hideErrorInIndicator;

	Future<bool> _updateCounts() async {
		final site = context.read<ImageboardSite>();
		await WidgetsBinding.instance.endOfFrame;
		if (!mounted) return false;
		final firstVisibleIndex = widget.listController.firstVisibleIndex;
		final lastVisibleIndex = widget.listController.lastVisibleIndex;
		if (firstVisibleIndex == -1 || lastVisibleIndex == -1 || (!widget.useTree && _filteredPosts == null) || (widget.useTree && _filteredItems == null)) {
			if (!_useCatalogCache) {
				return false;
			}
			if (!widget.passedFirstLoad && widget.useTree) {
				if (widget.thread == null) {
					_whiteCountBelow = 0;
					_greyCount = site.getThreadFromCatalogCache(widget.threadIdentifier)?.replyCount ?? 0;
					setState(() {});
				}
				return false;
			}
			if (widget.useTree) {
				assert(widget.thread != null);
				final catalogReplyCount = site.getThreadFromCatalogCache(widget.threadIdentifier)?.replyCount;
				if (catalogReplyCount != null) {
					_greyCount = widget.thread?.replyCount ?? 0;
					_whiteCountBelow = max(0, catalogReplyCount - _greyCount);
				}
			}
			else {
				_whiteCountBelow = widget.thread?.replyCount ??
					site.getThreadFromCatalogCache(widget.threadIdentifier)?.replyCount
					?? 0;
				_greyCount = 0;
			}
			_redCountBelow = 0;
			setState(() {});
			return false;
		}
		_youIds = widget.persistentState.replyIdsToYou() ?? {};
		final items = widget.listController.items.toList();
		final greyBelow = <int>{};
		final whiteAbove = <int>{};
		int extraWhiteAbove = 0;
		final whiteBelow = <int>{};
		int extraWhiteBelow = 0;
		final redAbove = <int>{};
		final redBelow = <int>{};
		if (!widget.passedFirstLoad) {
			_whiteCountBelow = max(0, (site.getThreadFromCatalogCache(widget.threadIdentifier)?.replyCount ?? 0) - (widget.thread?.replyCount ?? 0));
		}
		else {
			_whiteCountBelow = 0;
		}
		// TODO: Determine if this needs to be / can be memoized
		for (int i = 0; i < items.length - 1; i++) {
			if (items[i].isSyntheticParentOfId != null || widget.listController.isItemHidden(items[i]).isDuplicate) {
				continue;
			}
			if (i > lastVisibleIndex) {
				if (items[i].representsKnownStubChildren.isNotEmpty) {
					for (final stubChild in items[i].representsKnownStubChildren) {
						if (widget.persistentState.unseenPostIds.data.contains(stubChild)) {
							whiteBelow.add(stubChild);
						}
						else {
							greyBelow.add(stubChild);
						}
					}
				}
				else if (widget.persistentState.unseenPostIds.data.contains(items[i].item.id)) {
					if (items[i].representsUnloadedPages.isNotEmpty) {
						extraWhiteBelow += (site.postsPerPage ?? 1) * items[i].representsUnloadedPages.length;
					}
					else {
						whiteBelow.add(items[i].item.id);
						if (_youIds.contains(items[i].item.id)) {
							redBelow.add(items[i].item.id);
						}
					}
				}
				else {
					greyBelow.add(items[i].item.id);
				}
			}
			else if (i < firstVisibleIndex) {
				if (items[i].representsKnownStubChildren.isNotEmpty) {
					for (final stubChild in items[i].representsKnownStubChildren) {
						if (widget.persistentState.unseenPostIds.data.contains(stubChild)) {
							whiteAbove.add(stubChild);
						}
					}
				}
				else if (widget.persistentState.unseenPostIds.data.contains(items[i].item.id)) {
					if (items[i].representsUnloadedPages.isNotEmpty) {
						extraWhiteAbove += (site.postsPerPage ?? 1) * items[i].representsUnloadedPages.length;
					}
					else {
						whiteAbove.add(items[i].item.id);
						if (_youIds.contains(items[i].item.id)) {
							redAbove.add(items[i].item.id);
						}
					}
				}
			}
			else if (i > lastVisibleIndex) {
				greyBelow.add(items[i].item.id);
				for (final stubChild in items[i].representsKnownStubChildren) {
					greyBelow.add(stubChild);
				}
			}
		}
		if (!items.last.filterCollapsed) {
			if (items.last.representsKnownStubChildren.isNotEmpty) {
				for (final stubChild in items.last.representsKnownStubChildren) {
					if (widget.persistentState.unseenPostIds.data.contains(stubChild)) {
						whiteBelow.add(stubChild);
					}
					else {
						greyBelow.add(stubChild);
					}
				}
			}
			else if ((items.length - 1) > lastVisibleIndex) {
				if (widget.persistentState.unseenPostIds.data.contains(items.last.item.id)) {
					whiteBelow.add(items.last.item.id);
					if (_youIds.contains(items.last.item.id)) {
						redBelow.add(items.last.item.id);
					}
				}
			}
			else if (lastVisibleIndex < (items.length - 1)) {
				greyBelow.add(items.last.item.id);
			}
		}
		_greyCount = greyBelow.length;
		_whiteCountAbove = whiteAbove.length + extraWhiteAbove;
		_whiteCountBelow += whiteBelow.length + extraWhiteBelow; // Initialized before for-loop
		_redCountAbove = redAbove.length;
		_redCountBelow = redBelow.length;
		setState(() {});
		return true;
	}

	Future<bool> _onSlowScroll() async {
		if (widget.blocked) {
			return false;
		}
		final firstVisibleIndex = widget.listController.firstVisibleIndex;
		final lastVisibleIndex = widget.listController.lastVisibleIndex;
		_filteredItems ??= widget.listController.items.toList();
		final skip = widget.blocked || (_lastFirstVisibleIndex == firstVisibleIndex && _lastLastVisibleIndex == lastVisibleIndex && _lastItemsLength == widget.listController.itemsLength);
		if (firstVisibleIndex == -1) {
			_lastFirstVisibleIndex = -1;
		}
		if (_lastLastVisibleIndex == -1) {
			_lastLastVisibleIndex = -1;
		}
		if (skip) {
			return true;
		}
		final ok = await _updateCounts();
		if (ok) {
			_lastFirstVisibleIndex = firstVisibleIndex;
			_lastLastVisibleIndex = lastVisibleIndex;
			_lastItemsLength = widget.listController.itemsLength;
		}
		return ok;
	}

	Future<void> _pollForOnSlowScroll() async {
		_waitForRebuildTimer?.cancel();
		_waitForRebuildTimer = null;
		if (!await _onSlowScroll()) {
			_waitForRebuildTimer?.cancel();
			_waitForRebuildTimer = Timer.periodic(const Duration(milliseconds: 20), (t) async {
				if (!mounted || (await _onSlowScroll())) {
					t.cancel();
				}
			});
		}
	}

	@override
	void initState() {
		super.initState();
		_buttonsAnimationController = AnimationController(
			vsync: this,
			duration: const Duration(milliseconds: 300)
		);
		_buttonsAnimation = CurvedAnimation(
			parent: _buttonsAnimationController,
			curve: Curves.ease
		);
		_menuScrollController = ScrollController();
		widget.listController.slowScrolls.addListener(_onSlowScroll);
		_lastUpdatingNow = widget.listController.state?.updatingNow;
		_lastUpdatingNow?.addListener(_onUpdatingNowChange);
		if (widget.thread != null) {
			_filteredPosts = widget.persistentState.filteredPosts();
		}
		_useCatalogCache = widget.thread == null;
		_pollForOnSlowScroll();
		_lastFilter = Filter.of(context, listen: false);
	}

	@override
	void didUpdateWidget(_ThreadPositionIndicator oldWidget) {
		super.didUpdateWidget(oldWidget);
		if (widget.persistentState != oldWidget.persistentState) {
			_filteredPosts = null;
		}
		if (widget.thread != oldWidget.thread ||
				widget.useTree != oldWidget.useTree) {
			if (widget.thread == null) {
				_filteredPosts = null;
				_filteredItems = null;
				_useCatalogCache = true;
			}
			else {
				_filteredPosts = widget.persistentState.filteredPosts();
				_filteredItems = null; // Likely not built yet
				_useCatalogCache = false;
			}
			if (widget.threadIdentifier != oldWidget.threadIdentifier) {
				setState(() {
					_redCountBelow = 0;
					_whiteCountBelow = 0;
					_greyCount = 0;
				});
			}
			_pollForOnSlowScroll();
		}
		else if (widget.listController.itemsLength != _lastListControllerItemsLength || widget.useTree != oldWidget.useTree) {
			if (widget.useTree) {
				_filteredItems = widget.listController.items.toList();
			}
			else {
				_filteredPosts = widget.persistentState.filteredPosts();
			}
			_onSlowScroll();
		}
		_lastListControllerItemsLength = widget.listController.items.length;
		if (widget.listController != oldWidget.listController) {
			oldWidget.listController.slowScrolls.removeListener(_onSlowScroll);
			widget.listController.slowScrolls.addListener(_onSlowScroll);
		}
		if (widget.listController.state?.updatingNow != _lastUpdatingNow) {
			_lastUpdatingNow?.removeListener(_onUpdatingNowChange);
			_lastUpdatingNow = widget.listController.state?.updatingNow;
			_lastUpdatingNow?.addListener(_onUpdatingNowChange);
		}
		if (widget.searching && !oldWidget.searching) {
			_hideMenu();
		}
	}

	@override
	void didChangeDependencies() {
		super.didChangeDependencies();
		final masterDetailHint = context.read<MasterDetailHint?>();
		final foreground = masterDetailHint == null // Dev board in settings
				 	|| masterDetailHint.primaryInterceptorKey.currentState?.primaryScrollControllerTracker.value != null;
		if (foreground) {
			_scheduleAdditionalSafeAreaInsetsShow();
		}
		else {
			_scheduleAdditionalSafeAreaInsetsHide();
		}
		final newFilter = Filter.of(context);
		if (newFilter != _lastFilter) {
			_lastFilter = newFilter;
			// Reset some state
			if (widget.thread == null) {
				_filteredPosts = null;
				_filteredItems = null;
				_useCatalogCache = true;
			}
			else {
				_filteredPosts = widget.persistentState.filteredPosts();
				_filteredItems = null; // Likely not built yet
				_useCatalogCache = false;
			}
			_pollForOnSlowScroll();
		}
	}

	void _scheduleAdditionalSafeAreaInsetsShow() async {
		await Future.delayed(const Duration(milliseconds: 100));
		final scrollableHeight = _menuScrollController.tryPosition?.viewportDimension;
		if (scrollableHeight != null) {
			setAdditionalSafeAreaInsets('menu${widget.boardSemanticId}', EdgeInsets.only(bottom: scrollableHeight * Settings.instance.interfaceScale));
		}
	}

	void _scheduleAdditionalSafeAreaInsetsHide() async {
		await Future.delayed(const Duration(milliseconds: 100));
		setAdditionalSafeAreaInsets('menu${widget.boardSemanticId}', EdgeInsets.zero);
	}

	void _showMenu() {
		_buttonsAnimationController.forward();
		_scheduleAdditionalSafeAreaInsetsShow();
	}

	void _hideMenu() {
		_buttonsAnimationController.reverse();
		_scheduleAdditionalSafeAreaInsetsHide();
	}

	Future<void> _onUpdatingNowChange() async {
		await WidgetsBinding.instance.endOfFrame;
		if (mounted) {
			setState(() {});
		}
	}

	@override
	Widget build(BuildContext context) {
		final theme = context.watch<SavedTheme>();
		final useMaterial = ChanceTheme.materialOf(context);
		final radius = useMaterial ? const Radius.circular(4) : const Radius.circular(8);
		final scrollAnimationDuration = Settings.showAnimationsSetting.watch(context) ? const Duration(milliseconds: 200) : const Duration(milliseconds: 1);
		scrollToTop() => widget.listController.animateToIndex(0, duration: scrollAnimationDuration);
		scrollToBottom() {
			final lastVisibleIndex = widget.listController.lastVisibleIndex;
			if (lastVisibleIndex != -1) {
				final markAsRead = widget.listController.items
														.skip(lastVisibleIndex + 1)
														.where((p) => p.isSyntheticParentOfId == null && !widget.listController.isItemHidden(p).isHidden && p.representsUnloadedPages.isEmpty)
														.expand((p) => [p.item.id, ...p.representsKnownStubChildren])
														.toSet();
				widget.persistentState.unseenPostIds.data.removeAll(markAsRead);
				widget.persistentState.lastSeenPostId = markAsRead.fold<int>(0, max);
				widget.persistentState.didUpdate();
				runWhenIdle(const Duration(milliseconds: 500), widget.persistentState.save);
				_updateCounts();
			}
			widget.listController.animateToIndex(widget.listController.itemsLength - 1, alignment: 1.0, duration: scrollAnimationDuration);
		}
		showAttachmentsPage() async {
			const commonParentIds = [-101];
			final nextPostWithImage = widget.listController.items.skip(max(0, widget.listController.firstVisibleIndex - 1)).firstWhere((p) => p.item.attachments.isNotEmpty, orElse: () {
				return widget.listController.items.take(widget.listController.firstVisibleIndex).lastWhere((p) => p.item.attachments.isNotEmpty);
			});
			final imageboard = context.read<Imageboard>();
			final attachments = widget.listController.items.expand((item) {
				if (item.isSyntheticParentOfId != null || item.representsStubChildren || widget.listController.isItemHidden(item).isDuplicate) {
					return const <TaggedAttachment>[];
				}
				return item.item.attachments.map((a) => TaggedAttachment(
					attachment: a,
					semanticParentIds: commonParentIds.followedBy(item.parentIds),
					imageboard: imageboard,
					postId: item.item.id
				));
			}).toList();
			final initialAttachment = TaggedAttachment(
				attachment: nextPostWithImage.item.attachments.first,
				semanticParentIds: commonParentIds.followedBy(nextPostWithImage.parentIds),
				imageboard: imageboard,
				postId: nextPostWithImage.item.id
			);
			final found = <Attachment, TaggedAttachment>{};
			for (final a in attachments) {
				found.putIfAbsent(a.attachment, () => a);
			}
			found[initialAttachment.attachment] = initialAttachment;
			attachments.removeWhere((a) => found[a.attachment] != a);
			final dest = await Navigator.of(context).push<TaggedAttachment>(adaptivePageRoute(
				builder: (context) => ImageboardScope(
					imageboardKey: null,
					imageboard: imageboard,
					child: AttachmentsPage(
						attachments: attachments,
						zone: widget.zone,
						replyBoxZone: widget.replyBoxZone,
						initialAttachment: initialAttachment,
						threadState: widget.persistentState
						//onChange: (attachment) => widget.listController.animateTo((p) => p.attachment?.id == attachment.id)
					)
				)
			));
			if (dest != null) {
				final destPost = widget.thread?.posts.tryFirstWhere((p) => p.attachments.contains(dest.attachment));
				if (destPost != null) {
					widget.zone.onNeedScrollToPost?.call(destPost);
				}
			}
		}
		final youIds = widget.persistentState.youIds;
		final uncachedCount = widget.cachedAttachments.values.where((v) => !v.isCached).length;
		final uncachedMB = (widget.cachedAttachments.entries.map((e) => e.value.isCached ? 0 : e.key.sizeInBytes ?? 0).fold(0, (a, b) => a + b) / kMB);
		final uncachedMBIsUncertain = widget.cachedAttachments.entries.any((e) => !e.value.isCached && e.key.sizeInBytes == null);
		final cachingButtonLabel = '${uncachedMB.ceil()}${uncachedMBIsUncertain ? '+' : ''} MB';
		final showGalleryGridButton = Settings.showGalleryGridButtonSetting.watch(context);
		final showAttachmentsPageButton = Settings.showAttachmentsPageButtonSetting.watch(context);
		final replyButtonAtBottom = Settings.replyButtonAtBottomSetting.watch(context);
		final realImageCount = widget.listController.items.fold<int>(0, (t, a) => t + a.item.attachments.where((a) => a.type != AttachmentType.url).length);
		final postSortingMethod = widget.persistentState.effectivePostSortingMethod;
		final poll = widget.thread?.poll;
		final site = context.watch<ImageboardSite>();
		return Stack(
			alignment: widget.reversed ? Alignment.bottomLeft : Alignment.bottomRight,
			children: [
				AnimatedBuilder(
					animation: _buttonsAnimationController,
					builder: (context, child) => Transform(
						transform: Matrix4.translationValues(0, 100 - _buttonsAnimation.value * 100, 0),
						child: FadeTransition(
							opacity: _buttonsAnimation,
							child: IgnorePointer(
								ignoring: _buttonsAnimation.value < 0.5,
								child: Visibility(
									visible: _buttonsAnimation.value > 0.1,
									child: child!
								)
							)
						)
					),
					child: AnimatedPadding(
						key: _animatedPaddingKey,
						duration: const Duration(milliseconds: 200),
						curve: Curves.ease,
						padding: EdgeInsets.only(bottom: (widget.suggestedThread != null ? 50 : 0) + 50),
						child: SingleChildScrollView(
							// The contents are not really rectangular and have an intentionally transparent background
							hitTestBehavior: HitTestBehavior.deferToChild,
							reverse: true,
							primary: false,
							controller: _menuScrollController,
							child: Stack(
								children: [
									// To absorb scroll in padding around shortest buttons
									Positioned(
										top: 0,
										bottom: 0,
										left: widget.reversed ? 0 : null,
										right: widget.reversed ? null : 0,
										child: const SizedBox(
											width: 100,
											child: AbsorbPointer()
										)
									),
									Column(
										crossAxisAlignment: widget.reversed ? CrossAxisAlignment.start : CrossAxisAlignment.end,
										mainAxisSize: MainAxisSize.min,
										children: [
											for (final buttons in [
												[(describeCount(youIds.length, 'submission'), const Icon(CupertinoIcons.person, size: 19, applyTextScaling: true), youIds.isEmpty ? null : () {
														WeakNavigator.push(context, PostsPage(
															header: Container(
																color: theme.barColor,
																padding: const EdgeInsets.all(16),
																alignment: Alignment.center,
																child: Text(describeCount(youIds.length, 'submission'))
															),
															zone: widget.zone,
															postsIdsToShow: youIds.toList()..sort(),
															onTap: (post) {
																widget.listController.animateTo((p) => p.id == post.id);
																WeakNavigator.pop(context);
															}
														)
													);
												})],
												[(describeCount(_youIds.length, '(You)'), const Icon(CupertinoIcons.reply_all, size: 19, applyTextScaling: true), _youIds.isEmpty ? null : () {
														WeakNavigator.push(context, PostsPage(
															header: Container(
																color: theme.barColor,
																padding: const EdgeInsets.all(16),
																alignment: Alignment.center,
																child: Text(describeCount(_youIds.length, '(You)'))
															),
															zone: widget.zone,
															postsIdsToShow: _youIds.toList()..sort(),
															onTap: (post) {
																widget.listController.animateTo((p) => p.id == post.id);
																WeakNavigator.pop(context);
															}
														)
													);
												})],
												if (realImageCount > 0) [(
													describeCount(realImageCount, 'image'),
													const RotatedBox(
														quarterTurns: 1,
														child: Icon(CupertinoIcons.rectangle_split_3x1, size: 19, applyTextScaling: true)
													),
													showAttachmentsPage
												), (
													uncachedCount == 0 ? '' : 'Preload $uncachedCount${uncachedMB == 0 ? '' : ' (${uncachedMBIsUncertain ? '>' : ''}${uncachedMB.ceil()} MB)'}',
													const Icon(CupertinoIcons.cloud_download, size: 19, applyTextScaling: true),
													(widget.attachmentsCachingQueue.isEmpty && widget.cachedAttachments.values.any((v) => !v.isCached)) ? widget.startCaching : null
												)],
												[('Search', const Icon(CupertinoIcons.search, size: 19, applyTextScaling: true), widget.listController.focusSearch)],
												if (site.archives.isEmpty) [('Archive', const Icon(CupertinoIcons.archivebox, size: 19, applyTextScaling: true), null)]
												else [
													if (site.archives.length > 1) ('', const Icon(CupertinoIcons.gear, size: 19, applyTextScaling: true), () async {
														final archiveName = await pickArchive(context, context.read<Imageboard>(), [widget.persistentState.boardKey.s]);
														if (archiveName != null) {
															// Dreadful hack
															widget.loadFromArchive(archiveName);
														}
													}),
													if (widget.archiveToLoad != null) ('Live', const ImageboardIcon(applyTextScaling: true), () {
														widget.loadFromArchive(null);
													})
													else ('Archive', const Icon(CupertinoIcons.archivebox, size: 19, applyTextScaling: true), () async {
														widget.loadFromArchive('');
													})
												],
												if (widget.persistentState.autoTranslate) [('Original', const Icon(Icons.translate, size: 19, applyTextScaling: true), () {
													widget.persistentState.autoTranslate = false;
													widget.persistentState.translatedPosts.clear();
													widget.resetEnsureAllTranslatedError();
													widget.zone.clearTranslatedPosts();
													widget.persistentState.save();
													setState(() {});
												})]
												else [('Translate', const Icon(Icons.translate, size: 19, applyTextScaling: true), () async {
													widget.persistentState.autoTranslate = true;
													widget.persistentState.save();
													final posts = widget.persistentState.thread?.posts.toList() ?? <Post>[];
													widget.ensureAllTranslated(posts, interactive: true);
												})],
												[
													('${postSortingMethod == PostSortingMethod.none ? 'Sort' : postSortingMethod.displayName}...', const Icon(CupertinoIcons.sort_down, size: 19, applyTextScaling: true), () async {
														final defaultMethod = widget.persistentState.imageboard?.persistence.browserState.postSortingMethodPerBoard[widget.persistentState.boardKey] ?? widget.persistentState.imageboard?.persistence.browserState.postSortingMethod ?? PostSortingMethod.none;
														final choice = await showAdaptiveModalPopup<NullWrapper<PostSortingMethod>>(
															context: context,
															useRootNavigator: false,
															builder: (context) => AdaptiveActionSheet(
																title: const Text('Sort by...'),
																actions: [
																	AdaptiveActionSheetAction(
																		onPressed: () => Navigator.pop(context, const NullWrapper<PostSortingMethod>(null)),
																		isDefaultAction: widget.persistentState.postSortingMethod == null,
																		child: Text('Default (${defaultMethod.displayName})')
																	),
																	...PostSortingMethod.values.map((v) => AdaptiveActionSheetAction(
																		onPressed: () => Navigator.pop(context, NullWrapper(v)),
																		isDefaultAction: v == widget.persistentState.postSortingMethod,
																		child: Text(v.displayName)
																	))
																],
																cancelButton: AdaptiveActionSheetAction(
																	child: const Text('Cancel'),
																	onPressed: () => Navigator.pop(context)
																)
															)
														);
														if (choice == null) {
															return;
														}
														widget.persistentState.postSortingMethod = choice.value;
														widget.listController.state?.forceRebuildId++;
														widget.persistentState.save();
														widget.forceThreadRebuild();
													}),
													if (widget.useTree) ('Linear', const Icon(CupertinoIcons.list_bullet, size: 19), () => setState(() {
														widget.persistentState.useTree = false;
														widget.persistentState.save();
														widget.forceThreadRebuild();
													}))
													else ('Tree', const Icon(CupertinoIcons.list_bullet_indent, size: 19, applyTextScaling: true), () => setState(() {
														widget.persistentState.useTree = true;
														widget.persistentState.save();
														widget.forceThreadRebuild();
													}))
												],
												[
													if (!widget.useTree) ('Mark as last-seen', const Icon(CupertinoIcons.asterisk_circle, size: 19, applyTextScaling: true), _greyCount == 0 ? null : () async {
														final threadState = widget.persistentState;
														final lastVisibleItem = widget.listController.lastVisibleItem;
														int lastVisibleIndex = widget.listController.lastVisibleIndex;
														if (lastVisibleItem == null || lastVisibleIndex == -1) {
															alertError(context, Exception('Failed to find last visible post'), StackTrace.current);
															return;
														}
														lastVisibleIndex++; // start at first offscreen post visible
														final newlyUnseenPostIds = Iterable.generate(widget.listController.itemsLength - lastVisibleIndex, (i) => i + lastVisibleIndex).map((i) => widget.listController.getItem(i).item.id).toSet();
														final unseenPostIds = threadState.unseenPostIds.data.toSet();
														final highlightPosts = Map.of(widget.highlightPosts);
														final lastSeenPostId = threadState.lastSeenPostId;
														for (final id in newlyUnseenPostIds) {
															widget.highlightPosts[id] = ThreadPageState._kHighlightFull;
														}
														threadState.unseenPostIds.data.addAll(newlyUnseenPostIds);
														threadState.lastSeenPostId = lastVisibleItem.id;
														threadState.didUpdate();
														widget.listController.state?.forceRebuildId++;
														setState(() {});
														_onSlowScroll();
														widget.forceThreadRebuild();
														await threadState.save();
														if (context.mounted) {
															showUndoToast(
																context: context,
																message: 'Marked Post ${lastVisibleItem.id} as last-seen',
																onUndo: () async {
																	widget.highlightPosts.clear();
																	widget.highlightPosts.addAll(highlightPosts);
																	threadState.unseenPostIds.data.clear();
																	threadState.unseenPostIds.data.addAll(unseenPostIds);
																	threadState.lastSeenPostId = lastSeenPostId;
																	threadState.didUpdate();
																	widget.listController.state?.forceRebuildId++;
																	setState(() {});
																	_onSlowScroll();
																	widget.forceThreadRebuild();
																	await threadState.save();
																}
															);
														}
													}),
													('Mark as unread', const Icon(CupertinoIcons.xmark_circle_fill, size: 19, applyTextScaling: true), () {
														final ids = widget.persistentState.thread?.posts_.map((p) => p.id).toSet() ?? {};
														for (final id in ids) {
															widget.highlightPosts[id] = ThreadPageState._kHighlightFull;
														}
														widget.persistentState.unseenPostIds.data.addAll(ids);
														widget.persistentState.didUpdate();
														widget.persistentState.save();
														setState(() {});
														widget.forceThreadRebuild();
													}),
													('Mark as read', const Icon(CupertinoIcons.xmark_circle, size: 19, applyTextScaling: true), _whiteCountAbove <= 0 && _whiteCountBelow <= 0 && widget.persistentState.unseenPostIds.data.isEmpty && widget.highlightPosts.isEmpty ? null : () async {
														final threadState = widget.persistentState;
														final unseenPostIds = threadState.unseenPostIds.data.toSet();
														final highlightPosts = Map.of(widget.highlightPosts);
														final lastSeenPostId = threadState.lastSeenPostId;
														widget.highlightPosts.clear();
														threadState.unseenPostIds.data.clear();
														threadState.lastSeenPostId = threadState.thread?.posts_.fold<int>(0, (m, p) => max(m, p.id));
														threadState.didUpdate();
														widget.listController.state?.forceRebuildId++;
														setState(() {});
														_updateCounts();
														widget.forceThreadRebuild();
														await threadState.save();
														if (context.mounted) {
															showUndoToast(
																context: context,
																message: 'Marked as read',
																onUndo: () async {
																	widget.highlightPosts.addAll(highlightPosts);
																	threadState.unseenPostIds.data.addAll(unseenPostIds);
																	threadState.lastSeenPostId = lastSeenPostId;
																	threadState.didUpdate();
																	widget.listController.state?.forceRebuildId++;
																	setState(() {});
																	_onSlowScroll();
																	widget.forceThreadRebuild();
																	await threadState.save();
																}
															);
														}
													}),
													('Update', const Icon(CupertinoIcons.refresh, size: 19, applyTextScaling: true), widget.listController.update)
												],
												[('Top', const Icon(CupertinoIcons.arrow_up_to_line, size: 19, applyTextScaling: true), scrollToTop)],
												[
													('New posts', const Icon(CupertinoIcons.arrow_down, size: 19, applyTextScaling: true), _whiteCountBelow <= 0 ? null : () {
														final lastVisibleIndex = widget.listController.lastVisibleIndex;
														if (lastVisibleIndex == -1) {
															return;
														}
														int targetIndex = widget.listController.items.toList().asMap().entries.tryFirstWhere((entry) {
															return entry.key > lastVisibleIndex &&
																(widget.persistentState.unseenPostIds.data.contains(entry.value.item.id) || entry.value.representsKnownStubChildren.any(widget.persistentState.unseenPostIds.data.contains)) &&
																!entry.value.filterCollapsed;
														})?.key ?? -1;
														if (targetIndex != -1) {
															widget.listController.animateToIndex(targetIndex);
														}
													}),
													('Bottom', const Icon(CupertinoIcons.arrow_down_to_line, size: 19, applyTextScaling: true), scrollToBottom)
												],
												if (developerMode) ...widget.developerModeButtons
											]) Padding(
												padding: const EdgeInsets.only(bottom: 16, left: 16, right: 16),
												child: Wrap(
													alignment: widget.reversed ? WrapAlignment.start : WrapAlignment.end,
													runAlignment: WrapAlignment.end,
													runSpacing: 16,
													spacing: 8,
													children: buttons.map((button) =>
														AdaptiveFilledButton(
															disabledColor: theme.primaryColorWithBrightness(0.4),
															padding: const EdgeInsets.all(8),
															minimumSize: Size.zero,
															onPressed: button.$3 == null ? null : () {
																lightHapticFeedback();
																button.$3?.call();
																_hideMenu();
															},
															child: Row(
																mainAxisSize: MainAxisSize.min,
																children: [
																	Text(button.$1),
																	if (button.$1.isNotEmpty) const SizedBox(width: 8),
																	button.$2
																]
															)
														)
													).toList()
												)
											)
										]
									)
								]
							)
						)
					)
				),
				Column(
					mainAxisSize: MainAxisSize.min,
					crossAxisAlignment: widget.reversed ? CrossAxisAlignment.start : CrossAxisAlignment.end,
					children: [
						if (widget.searching)
							Padding(
								padding: const EdgeInsets.only(left: 20, right: 20, bottom: 20),
								child: SegmentedWidget(
									radius: radius,
									segments: [
										SegmentedWidgetSegment(
											color: theme.primaryColorWithBrightness(0.6),
											child: Row(
												mainAxisSize: MainAxisSize.min,
												children: [
													Icon(CupertinoIcons.search, color: theme.backgroundColor, size: 19, applyTextScaling: true),
													AnimatedBuilder(
														animation: widget.listController,
														builder: (context, _) {
															if (widget.listController.state?.searching != true) {
																// No actual filter entered yet
																return const SizedBox.shrink();
															}
															return Padding(
																padding: const EdgeInsets.only(left: 8),
																child: Text(describeCount(widget.listController.itemsLength, 'result'), style: TextStyle(
																	color: theme.backgroundColor
																))
															);
														}
													)
												]
											)
										),
										SegmentedWidgetSegment(
											color: theme.primaryColor,
											onPressed: widget.listController.state?.closeSearch,
											child: Text('Close', style: TextStyle(color: theme.backgroundColor))
										)
									]
								)
							)
						else ...[
							if (!widget.blocked && widget.suggestedThread != null) Padding(
								padding: const EdgeInsets.only(left: 16, right: 16, bottom: 8),
								child: Builder(
									builder: (context) {
										List<Widget> children = [
											CupertinoButton(
												onPressed: () async {
													widget.suggestedThread?.onReject.call();
												},
												padding: EdgeInsets.zero,
												minimumSize: Size.zero,
												child: const Icon(CupertinoIcons.xmark, size: 19, applyTextScaling: true)
											),
											const SizedBox(width: 4),
											AdaptiveFilledButton(
												onPressed: () async {
													widget.suggestedThread?.onAccept.call();
												},
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												child: Row(
													mainAxisSize: MainAxisSize.min,
													crossAxisAlignment: CrossAxisAlignment.center,
													children: [
														Text('New ${widget.suggestedThread?.label} thread'),
														const SizedBox(width: 4),
														const Icon(CupertinoIcons.arrow_right, size: 18, applyTextScaling: true),
													]
												)
											)
										];
										if (widget.reversed) {
											children = children.reversed.toList();
										}
										return Row(
											mainAxisSize: MainAxisSize.min,
											children: children
										);
									}
								)
							),
							Builder(
								builder: (context) {
									final children = [
										if (!widget.blocked && widget.attachmentsCachingQueue.isNotEmpty) ...[
											AdaptiveFilledButton(
												onPressed: () async {
													final cancel = await confirm(context, 'Cancel preloading?');
													if (mounted && cancel) {
														widget.attachmentsCachingQueue.clear(); // Hacky...
													}
												},
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												child: Row(
													mainAxisSize: MainAxisSize.min,
													crossAxisAlignment: CrossAxisAlignment.center,
													children: [
														Icon(Adaptive.icons.photo, size: 19, applyTextScaling: true),
														ConstrainedBox(
															constraints: BoxConstraints(
																minWidth: MediaQuery.textScalerOf(context).scale(24) * max(1, 0.5 * cachingButtonLabel.length)
															),
															child: Text(cachingButtonLabel, textAlign: TextAlign.center),
														),
														CupertinoActivityIndicator(
															color: theme.backgroundColor
														),
													]
												)
											),
											const SizedBox(width: 8)
										],
										if (!widget.blocked && widget.listController.state?.originalList != null) AnimatedBuilder(
											animation: widget.listController,
											builder: (context, _) => ValueListenableBuilder(
												valueListenable: widget.listController.updatingNow,
												builder: (context, pair, _) {
													if (pair == null) {
														return const SizedBox.shrink();
													}
													return Row(
														mainAxisSize: MainAxisSize.min,
														children: [
															HiddenCancelButton(
																cancelToken: pair.cancelToken,
																icon: const Icon(CupertinoIcons.xmark, size: 19, applyTextScaling: true),
																alignment: Alignment.centerLeft
															),
															const SizedBox(
																width: 16,
																height: 16,
																child: CircularProgressIndicator.adaptive()
															),
															const SizedBox(width: 8)
														]
													);
												}
											)
										),
										if (!widget.blocked && (widget.persistentState.thread?.archiveName != null || (widget.persistentState.thread?.isArchived ?? widget.archiveToLoad != null))) AnimatedBuilder(
											animation: widget.listController.scrollController ?? const AlwaysStoppedAnimation(null),
											builder: (context, child) => AnimatedCrossFade(
												firstChild: child!,
												secondChild: const SizedBox.shrink(),
												alignment: Alignment.centerLeft,
												crossFadeState: (widget.listController.scrollController?.tryPosition?.extentAfter ?? 100) > 50 ? CrossFadeState.showFirst : CrossFadeState.showSecond,
												duration: const Duration(milliseconds: 350),
												sizeCurve: Curves.ease,
												firstCurve: Curves.ease,
												secondCurve: Curves.ease,
											),
											child: Row(
												mainAxisSize: MainAxisSize.min,
												children: [
													Icon(CupertinoIcons.archivebox, color: theme.primaryColor.withValues(alpha: 0.5), applyTextScaling: true),
													if (widget.persistentState.thread?.archiveName case String archiveName)
														Text(' $archiveName', style: TextStyle(color: theme.primaryColor.withValues(alpha: 0.5))),
													const SizedBox(width: 8)
												]
											)
										)
										else if (!widget.blocked && (widget.persistentState.thread?.isDeleted ?? false)) ...[
											Icon(CupertinoIcons.trash, color: theme.primaryColor.withValues(alpha: 0.5), applyTextScaling: true),
											const SizedBox(width: 8)
										],
										if (!widget.blocked && (widget.persistentState.thread?.isLocked ?? false)) ...[
											Icon(CupertinoIcons.lock, color: theme.primaryColor.withValues(alpha: 0.5), applyTextScaling: true),
											const SizedBox(width: 8)
										],
										if (!widget.blocked && (widget.persistentState.thread?.isSticky ?? false)) ...[
											Icon(CupertinoIcons.pin, color: theme.primaryColor.withValues(alpha: 0.5), applyTextScaling: true),
											const SizedBox(width: 8)
										],
										if (!widget.blocked && (widget.persistentState.thread?.stickyReplyCap != null)) ...[
											Icon(CupertinoIcons.repeat, color: theme.primaryColor.withValues(alpha: 0.5), applyTextScaling: true),
											const SizedBox(width: 8)
										],
										if (widget.listController.state?.error case ValueListenable<(Object, StackTrace)?> listenable when !widget.blocked && widget.listController.itemsLength > 0) ValueListenableBuilder(
											valueListenable: listenable,
											builder: (context, error, _) {
												if (error == null || error.$1 == _hideErrorInIndicator) {
													return const SizedBox.shrink();
												}
												final remedy = widget.listController.state?.widget.remedies[error.$1.runtimeType] ?? switch (ExtendedException.extract(error.$1)?.remedies.entries.tryFirst) {
													final remedy? => (remedy.key, () => remedy.value(context)),
													null => null
												};
												return Padding(
													padding: const EdgeInsets.only(right: 8),
													child: SegmentedWidget(
														radius: radius,
														segments: [
															SegmentedWidgetSegment(
																color: theme.primaryColorWithBrightness(0.6),
																onPressed: () => alertError(context, error.$1, error.$2, barrierDismissible: true, actions: {
																	'Hide': () {
																		_hideErrorInIndicator = error.$1;
																		setState(() {});
																	},
																	'Retry': () {} // The afterFix will do everything
																}, afterFix: () async {
																	if (_hideErrorInIndicator == error.$1) {
																		// Lazy way to just skip update() after 'Hide'
																		return;
																	}
																	await widget.listController.update();
																}),
																child: Row(
																	mainAxisSize: MainAxisSize.min,
																	children: [
																		Icon(CupertinoIcons.exclamationmark_triangle, size: 19, color: theme.backgroundColor, applyTextScaling: true),
																		AncestorScrollBuilder(
																			builder: (context, direction, child) => AnimatedCrossFade(
																				firstChild: child!,
																				secondChild: const SizedBox.shrink(),
																				alignment: Alignment.centerLeft,
																				crossFadeState: direction == VerticalDirection.down ? CrossFadeState.showSecond : CrossFadeState.showFirst,
																				duration: const Duration(milliseconds: 250),
																				sizeCurve: Curves.ease,
																				firstCurve: Curves.ease,
																				secondCurve: Curves.ease,
																			),
																			child: Padding(
																				padding: const EdgeInsets.only(left: 4),
																				child: ConstrainedBox(
																				constraints: const BoxConstraints(maxWidth: 200),
																					child: Text(switch (error.$1) {
																						ThreadNotFoundException() => '404',
																						Object obj => obj.toStringDioShort()
																					}, style: TextStyle(
																						color: theme.backgroundColor
																					), maxLines: 1, overflow: TextOverflow.ellipsis)
																				)
																			)
																		)
																	]
																)
															),
															if (remedy != null) SegmentedWidgetSegment(
																color: theme.secondaryColor,
																onPressed: () async {
																	await remedy.$2();
																	await widget.listController.update();
																},
																child: Text(remedy.$1, style: TextStyle(
																	color: theme.primaryColor
																))
															)
														]
													)
												);
											}
										),
										if (!widget.blocked && (widget.listController.state?.treeBuildingFailed ?? false)) ...[
											CupertinoButton(
												color: Colors.red,
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												onPressed: () => alertError(context, 'Tree too complex!\nLarge reply chains mean this thread can not be shown in tree mode.', null),
												child: Icon(CupertinoIcons.exclamationmark, color: theme.backgroundColor, size: 19, applyTextScaling: true)
											),
											const SizedBox(width: 8)
										],
										if (widget.ensureAllTranslatedError case final error? when !widget.blocked) ...[
											AdaptiveFilledButton(
												color: Colors.red,
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												onPressed: () async {
													final posts = widget.persistentState.thread?.posts.toList() ?? <Post>[];
													if (error.$1 is NativeTranslationCancelledException || error.$1 is NativeTranslationNeedsInteractionException) {
														await widget.ensureAllTranslated(posts, interactive: true);
														return;
													}
													await alertError(context, error.$1, error.$2, actions: {
														if (error.$1 is! TranslationQuotaExhaustedException) 'Retry': () => widget.ensureAllTranslated(posts, interactive: true)
													});
												},
												child: Row(
													mainAxisSize: MainAxisSize.min,
													children: [
														Icon(Icons.translate, color: theme.backgroundColor, size: 19, applyTextScaling: true),
														if (error.$1 is NativeTranslationCancelledException || error.$1 is NativeTranslationNeedsInteractionException) ...[
															const SizedBox(width: 8),
															Text('Download', style: TextStyle(color: theme.backgroundColor))
														]
													]
												)
											),
											const SizedBox(width: 8)
										],
										if (widget.replyBoxKey.currentState case ReplyBoxState replyBoxState) ValueListenableBuilder(
											valueListenable: replyBoxState.postingPost,
											builder: (context, postingPost, _) {
												if (postingPost == null || replyBoxState.show) {
													return const SizedBox.shrink();
												}
												return Padding(
													padding: const EdgeInsets.only(right: 8),
													child: AnimatedBuilder(
														animation: postingPost,
														builder: (context, _) {
															final pair = postingPost.pair;
															return AdaptiveFilledButton(
																padding: const EdgeInsets.all(8),
																minimumSize: Size.zero,
																color: theme.primaryColorWithBrightness(0.6),
																onPressed: pair != null && pair.highPriority ? () => pair.action(context) : replyBoxState.toggleReplyBox,
																child: AnimatedSize(
																	duration: const Duration(milliseconds: 200),
																	curve: Curves.ease,
																	child: Row(
																		children: [
																			Icon(CupertinoIcons.reply, color: theme.backgroundColor, size: 19, applyTextScaling: true),
																			const SizedBox(width: 4),
																			DebouncedBuilder(
																				value: pair?.label ?? postingPost.statusText,
																				period: const Duration(milliseconds: 100),
																				builder: (s) => Text(s, style: TextStyle(color: theme.backgroundColor))
																			),
																			if (pair != null) TimedRebuilder(
																				interval: () => const Duration(seconds: 1),
																				function: () => formatDuration(pair.deadline.difference(DateTime.now()).clampAboveZero),
																				builder: (context, delta) => Text(
																					' ($delta)',
																					style: CommonTextStyles.tabularFigures
																				)
																			),
																			if (postingPost.isActivelyProcessing) ...[
																				const SizedBox(width: 8),
																				SizedBox(
																					width: 10,
																					height: 10,
																					child: ColorFiltered(
																						colorFilter: !useMaterial ? const ColorFilter.matrix([
																							-1, 0, 0, 0, 255,
																							0, -1, 0, 0, 255,
																							0, 0, -1, 0, 255,
																							0, 0, 0, 1, 0
																						]) :  const ColorFilter.matrix([
																							1, 0, 0, 0, 0,
																							0, 1, 0, 0, 0,
																							0, 0, 1, 0, 0,
																							0, 0, 0, 1, 0
																						]),
																						child: CircularProgressIndicator.adaptive(
																							valueColor: AlwaysStoppedAnimation(theme.backgroundColor),
																						)
																					)
																				),
																				const SizedBox(width: 4)
																			]
																		]
																	)
																)
															);
														}
													)
												);
											}
										),
										if (poll != null) ...[
											AdaptiveFilledButton(
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												onPressed: () => WeakNavigator.push(context, OverscrollModalPage(
													child: PollWidget(poll: poll)
												)),
												child: Icon(Icons.bar_chart, size: 19, color: theme.backgroundColor, applyTextScaling: true)
											),
											const SizedBox(width: 8),
										],
										if (showGalleryGridButton && realImageCount > 1) ...[
											AdaptiveFilledButton(
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												onPressed: widget.openGalleryGrid,
												child: Row(
													mainAxisSize: MainAxisSize.min,
													crossAxisAlignment: CrossAxisAlignment.center,
													children: [
														Icon(CupertinoIcons.square_grid_2x2, size: 19, color: theme.backgroundColor, applyTextScaling: true),
														const SizedBox(width: 4),
														Text(describeCount(realImageCount, 'image'), style: TextStyle(
															color: theme.backgroundColor
														))
													]
												)
											),
											const SizedBox(width: 8),
										],
										if (showAttachmentsPageButton && realImageCount > 1) ...[
											AdaptiveFilledButton(
												padding: const EdgeInsets.all(8),
												minimumSize: Size.zero,
												onPressed: showAttachmentsPage,
												child: Row(
													mainAxisSize: MainAxisSize.min,
													crossAxisAlignment: CrossAxisAlignment.center,
													children: [
														RotatedBox(
															quarterTurns: 1,
															child: Icon(CupertinoIcons.rectangle_split_3x1, size: 19, color: theme.backgroundColor, applyTextScaling: true)
														),
														const SizedBox(width: 4),
														Text(describeCount(realImageCount, 'image'), style: TextStyle(
															color: theme.backgroundColor
														))
													]
												)
											),
											const SizedBox(width: 8),
										],
										if (replyButtonAtBottom && site.supportsPosting) ...[
											ValueListenableBuilder(
												valueListenable: Combining2ValueListenable(
													child1: MappingValueListenable(
														parent: Outbox.instance,
														mapper: (o) =>
															o.queuedPostsFor(widget.persistentState.imageboardKey, widget.threadIdentifier.boardKey, widget.threadIdentifier.id).where((e) => e.state.isSubmittable).length
													),
													child2: MappingValueListenable(
														parent: Outbox.instance,
														mapper: (o) => o.submittableCount - o.queuedPostsFor(widget.persistentState.imageboardKey, widget.threadIdentifier.boardKey, widget.threadIdentifier.id).where((e) => e.state.isSubmittable).length
													),
													combine: (v1, v2) => (thisThread: v1, otherThreads: v2)
												),
												builder: (context, counts, _) => SegmentedWidget(
													radius: radius,
													segments: [
														if (counts.otherThreads > 0 && !(widget.replyBoxKey.currentState?.show ?? false)) SegmentedWidgetSegment(
															color: theme.primaryColorWithBrightness(0.8),
															child: Text('${counts.otherThreads}', style: TextStyle(
																color: theme.backgroundColor
															))
														),
														if (counts.thisThread > 0 && !(widget.replyBoxKey.currentState?.show ?? false)) SegmentedWidgetSegment(
															color: theme.secondaryColor,
															child: Text('${counts.thisThread}', style: TextStyle(
																color: (theme.secondaryColor.computeLuminance() > 0.5) ? Colors.black : Colors.white
															))
														),
														SegmentedWidgetSegment(
															color: widget.persistentState.disableUpdates ? theme.primaryColorWithBrightness(0.6) : theme.primaryColor,
															onPressed: () {
																if ((context.read<MasterDetailLocation?>()?.isVeryConstrained ?? false) && widget.replyBoxKey.currentState?.show != true) {
																	widget.popOutReplyBox(null);
																}
																else {
																	widget.replyBoxKey.currentState?.toggleReplyBox();
																}
																setState(() {});
															},
															child: Icon(
																(widget.replyBoxKey.currentState?.show ?? false) ? CupertinoIcons.arrowshape_turn_up_left_fill : CupertinoIcons.reply,
																size: 20,
																color: theme.backgroundColor,
																applyTextScaling: true
															)
														)
													]
												)
											),
											const SizedBox(width: 8)
										],
										if (_whiteCountAbove > 0) GestureDetector(
											onLongPress: () {
												scrollToTop();
												mediumHapticFeedback();
											},
											child: CupertinoButton(
												padding: EdgeInsets.zero,
												child: Builder(
													builder: (context) {
														final segments = [
															if (_redCountAbove > 0) SegmentedWidgetSegment(
																color: theme.secondaryColor,
																child: Text(
																	_redCountAbove.toString(),
																	textAlign: TextAlign.center
																)
															),
															if (_whiteCountAbove > 0) SegmentedWidgetSegment(
																color: theme.primaryColor,
																child: Row(
																	mainAxisSize: MainAxisSize.min,
																	children: [
																		Container(
																			constraints: BoxConstraints(
																				minWidth: MediaQuery.textScalerOf(context).scale(24) * max(1, 0.5 * _whiteCountAbove.numberOfDigitsLinear)
																			),
																			child: Text(
																				_whiteCountAbove.toString(),
																				style: TextStyle(
																					color: theme.backgroundColor
																				),
																				textAlign: TextAlign.center
																			)
																		),
																		Icon(CupertinoIcons.arrow_up, color: theme.backgroundColor, size: 19, applyTextScaling: true)
																	]
																)
															)
														];
														return Padding(
															padding: const EdgeInsets.only(right: 8),
															child: SegmentedWidget(
																radius: radius,
																segments: widget.reversed ? segments.reversed.toList() : segments
															)
														);
													}
												),
												onPressed: () {
													final firstVisibleIndex = widget.listController.firstVisibleIndex;
													int targetIndex = widget.listController.items.toList().asMap().entries.tryLastWhere((entry) {
														return entry.key < firstVisibleIndex &&
															(widget.persistentState.unseenPostIds.data.contains(entry.value.item.id) || entry.value.representsKnownStubChildren.any(widget.persistentState.unseenPostIds.data.contains)) &&
															entry.value.isSyntheticParentOfId == null && !widget.listController.isItemHidden(entry.value).isDuplicate &&
															// First try to find a non-stub
															!entry.value.representsStubChildren;
													})?.key ?? widget.listController.items.toList().asMap().entries.tryLastWhere((entry) {
														return entry.key < firstVisibleIndex &&
															(widget.persistentState.unseenPostIds.data.contains(entry.value.item.id) || entry.value.representsKnownStubChildren.any(widget.persistentState.unseenPostIds.data.contains)) &&
															entry.value.isSyntheticParentOfId == null && !widget.listController.isItemHidden(entry.value).isDuplicate;
													})?.key ?? -1;
													if (targetIndex != -1) {
														widget.resetLayoutIndexes();
														widget.glowPost(widget.listController.getItem(targetIndex).item.id);
														widget.listController.animateToIndex(targetIndex);
													}
												}
											)
										),
										GestureDetector(
											onLongPress: () {
												final position = widget.listController.scrollController?.tryPosition;
												if (position != null && position.extentAfter < 200 && position.extentBefore > 200) {
													scrollToTop();
												}
												else {
													scrollToBottom();
												}
												mediumHapticFeedback();
											},
											onPanStart: (details) {
												_skipNextSwipe = eventTooCloseToEdge(details.globalPosition);
											},
											onPanEnd: (details) {
												if (_skipNextSwipe) {
													return;
												}
												final position = widget.listController.scrollController?.tryPosition;
												if ((-1 * details.velocity.pixelsPerSecond.dy) > details.velocity.pixelsPerSecond.dx.abs()) {
													mediumHapticFeedback();
													if (position != null && position.extentAfter > 0) {
														scrollToBottom();
													}
													else {
														// Not possible, do a "double buzz"
														Future.delayed(const Duration(milliseconds: 100), mediumHapticFeedback);
													}
												}
												else if (details.velocity.pixelsPerSecond.dy > details.velocity.pixelsPerSecond.dx.abs()) {
													mediumHapticFeedback();
													if (position != null && position.extentBefore > 0) {
														scrollToTop();
													}
													else {
														// Not possible, do a "double buzz"
														Future.delayed(const Duration(milliseconds: 100), mediumHapticFeedback);
													}
												}
											},
											child: CupertinoButton(
												padding: EdgeInsets.zero,
												child: Builder(
													builder: (context) {
														final segments = [
															if (_redCountBelow > 0) SegmentedWidgetSegment(
																color: theme.secondaryColor,
																child: Text(
																	_redCountBelow.toString(),
																	textAlign: TextAlign.center
																)
															),
															if (_whiteCountBelow == 0 || _greyCount > 0) SegmentedWidgetSegment(
																color: theme.primaryColorWithBrightness(0.6),
																child: Container(
																	constraints: BoxConstraints(
																		minWidth: MediaQuery.textScalerOf(context).scale(24) * max(1, 0.5 * _greyCount.numberOfDigitsLinear)
																	),
																	child: Text(
																		_greyCount.toString(),
																		style: TextStyle(
																			color: theme.backgroundColor
																		),
																		textAlign: TextAlign.center
																	)
																)
															),
															if (_whiteCountBelow > 0) SegmentedWidgetSegment(
																color: theme.primaryColor,
																child: Container(
																	constraints: BoxConstraints(
																		minWidth: MediaQuery.textScalerOf(context).scale(24) * max(1, 0.5 * _whiteCountBelow.numberOfDigitsLinear)
																	),
																	child: Text(
																		_whiteCountBelow.toString(),
																		style: TextStyle(
																			color: theme.backgroundColor
																		),
																		textAlign: TextAlign.center
																	)
																)
															)
														];
														return SegmentedWidget(
															radius: radius,
															segments: widget.reversed ? segments.reversed.toList() : segments
														);
													}
												),
												onPressed: () {
													lightHapticFeedback();
													if (_buttonsAnimation.value > 0.5) {
														_hideMenu();
													}
													else {
														_showMenu();
													}
												}
											)
										)
									];
									return SingleChildScrollView(
										padding: const EdgeInsets.only(bottom: 16, left: 16, right: 16),
										scrollDirection: Axis.horizontal,
										reverse: true,
										child: Row(
											mainAxisSize: MainAxisSize.min,
											crossAxisAlignment: CrossAxisAlignment.center,
											children: widget.reversed ? children.reversed.toList() : children
										)
									);
								}
							)
						]
					]
				)
			]
		);
	}

	@override
	void dispose() {
		super.dispose();
		widget.listController.slowScrolls.removeListener(_onSlowScroll);
		widget.listController.state?.updatingNow.removeListener(_onUpdatingNowChange);
		_buttonsAnimationController.dispose();
		_menuScrollController.dispose();
		_waitForRebuildTimer?.cancel();
		WidgetsBinding.instance.addPostFrameCallback((_) {
			_scheduleAdditionalSafeAreaInsetsHide();
		});
	}
}

class _ThreadScrollbar extends StatefulWidget {
	final PersistentThreadState persistentState;
	final RefreshableListController<Post> listController;
	final Set<int> hotPostIds;
	final Map<int, HighlightColor> highlightedPostIds;

	const _ThreadScrollbar({
		required this.persistentState,
		required this.listController,
		required this.hotPostIds,
		required this.highlightedPostIds
	});

	@override
	createState() => _ThreadScrollbarState();
}

class _ThreadScrollbarState extends State<_ThreadScrollbar> {
	ValueListenable<bool> isScrollingNotifier = const StoppedValueListenable(false);
	bool show = false;
	int things = 0;
	Timer? hideTimer;

	@override
	void initState() {
		super.initState();
		widget.listController.slowScrolls.addListener(_onSlowScroll);
		widget.persistentState.addListener(_onPersistentStateUpdate);
		things = Object.hash(widget.persistentState.youIds.length, widget.persistentState.replyIdsToYou()?.length ?? 0, widget.hotPostIds.length, widget.highlightedPostIds.length);
	}
	
	void _onSlowScroll() {
		final newIsScrollingNotifier = widget.listController.scrollController?.tryPosition?.isScrollingNotifier;
		if (isScrollingNotifier != newIsScrollingNotifier) {
			isScrollingNotifier.removeListener(_onIsScrolling);
			isScrollingNotifier = newIsScrollingNotifier ?? const StoppedValueListenable(false);
			isScrollingNotifier.addListener(_onIsScrolling);
			_onIsScrolling();
		}
	}

	void _onPersistentStateUpdate() {
		final newThings = Object.hash(widget.persistentState.youIds.length, widget.persistentState.replyIdsToYou()?.length ?? 0, widget.hotPostIds.length, widget.highlightedPostIds.length);
		if (newThings != things) {
			setState(() {
				things = newThings;
			});
		}
	}

	void _onIsScrolling() {
		if (!mounted) {
			return;
		}
		final isScrolling = isScrollingNotifier.value;
		if (isScrolling && !show) {
			Future.microtask(() => setState(() {
				show = true;
			}));
		}
		else if (!isScrolling && show) {
			hideTimer?.cancel();
			hideTimer = Timer(
				Settings.instance.materialStyle ? const Duration(milliseconds: 600) : const Duration(milliseconds: 1200),
				() => setState(() {
					show = false;
				})
			);
		}
		else if (isScrolling && show && hideTimer != null) {
			hideTimer?.cancel();
			hideTimer = null;
		}
	}

	@override
	void didUpdateWidget(_ThreadScrollbar oldWidget) {
		super.didUpdateWidget(oldWidget);
		if (widget.listController != oldWidget.listController) {
			oldWidget.listController.slowScrolls.removeListener(_onSlowScroll);
			widget.listController.slowScrolls.addListener(_onSlowScroll);
			_onSlowScroll();
		}
		if (widget.persistentState != oldWidget.persistentState) {
			oldWidget.persistentState.removeListener(_onPersistentStateUpdate);
			widget.persistentState.addListener(_onPersistentStateUpdate);
		}
		_onPersistentStateUpdate();
	}

	@override
	Widget build(BuildContext context) {
		if (things == Object.hash(0, 0, 0, 0)) {
			return const SizedBox();
		}
		final theme = context.watch<SavedTheme>();
		final scrollbarThickness = Settings.scrollbarThicknessSetting.watch(context);
		final material = Settings.instance.materialStyle;
		return AnimatedOpacity(
			duration: material ? const Duration(milliseconds: 300) : const Duration(milliseconds: 250),
			opacity: show ? 0.99 : 0,
			curve: Curves.fastOutSlowIn,
			child: CustomPaint(
				painter: _ThreadScrollbarCustomPainter(
					items: widget.listController.items.toList(),
					youIds: widget.persistentState.youIds.toSet(),
					replyIdsToYou: widget.persistentState.replyIdsToYou()?.toSet() ?? const {},
					highlightedIds: widget.highlightedPostIds.map((k, v) => MapEntry(k, v.resolve(context))),
					hotIds: widget.hotPostIds,
					theme: theme
				),
				child: SizedBox(width: scrollbarThickness + (material ? 0 : 6 /* crossAxisMargin */))
			)
		);
	}

	@override
	void dispose() {
		super.dispose();
		widget.listController.slowScrolls.removeListener(_onSlowScroll);
		widget.persistentState.removeListener(_onPersistentStateUpdate);
		hideTimer?.cancel();
	}
}

class _ThreadScrollbarCustomPainter extends CustomPainter {
	final List<RefreshableListItem<Post>> items;
	final Set<int> youIds;
	final Set<int> replyIdsToYou;
	final Map<int, Color> highlightedIds;
	final Set<int> hotIds;
	final SavedTheme theme;

	_ThreadScrollbarCustomPainter({
		required this.items,
		required this.youIds,
		required this.replyIdsToYou,
		required this.highlightedIds,
		required this.hotIds,
		required this.theme
	});

	// Don't shrink the segment shorter than 12 points
	static const _kMinHeight = 12.0;
	
	@override
	void paint(ui.Canvas canvas, ui.Size size) {
		if (items.length < 5) {
			// It would look garish, and also break loop assumptions later
			return;
		}
		final youPaint = ui.Paint()..color = theme.secondaryColor;
		final replyToYouPaint = ui.Paint()..color = theme.secondaryColor.towardsBlack(0.5);
		final highlightedPaints = <Color, Paint>{};
		final hotPaint = ui.Paint()..color = theme.secondaryColor.shiftHue(90);
		canvas.saveLayer(null, Paint()..color = Colors.white.withValues(alpha: 0.5)..blendMode = BlendMode.multiply);
		final hd = size.height / (items.length + 1);
		List<Paint?> slots = items.map((item) {
			if (youIds.contains(item.id)) {
				return youPaint;
			}
			if (replyIdsToYou.contains(item.id)) {
				return replyToYouPaint;
			}
			if (highlightedIds[item.id] case final color?) {
				return highlightedPaints[color] ??= ui.Paint()..color = color;
			}
			if (hotIds.contains(item.id)) {
				return hotPaint;
			}
			return null;
		}).toList();
		// Bleed color into empty adjacent "slots"
		final bleedPasses = (_kMinHeight / hd).ceil() - 1;
		for (int pass = 0; pass < bleedPasses; pass++) {
			final newSlots = slots.toList();
			newSlots[0] ??= slots[1];
			for (int i = 1; i < items.length - 1; i++) {
				if (newSlots[i] != null) {
					continue;
				}
				final before = slots[i - 1];
				final after = slots[i + 1];
				if ((before ?? after) == (after ?? before)) {
					newSlots[i] = before ?? after;
				}
			}
			newSlots[slots.length - 1] ??= slots[slots.length - 2];
			slots = newSlots;
		}
		// Now merge adjacent slots into Rects
		Paint? lastPaint;
		double y0 = 0;
		for (int i = 0; i < slots.length; i++) {
			final paint = slots[i];
			if (paint == null) {
				if (lastPaint != null) {
					// End of block
					canvas.drawRect(Rect.fromLTRB(0, y0, size.width, (i + 1) * hd), lastPaint);
					lastPaint = null;
				}
				continue;
			}
			if (lastPaint == null) {
				// Start of block
				y0 = i * hd;
				lastPaint = paint;
			}
			else if (paint == lastPaint) {
				// Continue of block, no-op
			}
			else {
				// End of block, start of new block
				final y = (i + 0.5) * hd;
				canvas.drawRect(Rect.fromLTRB(0, y0, size.width, y), lastPaint);
				lastPaint = paint;
				y0 = y;
				lastPaint = paint;
			}
		}
		if (lastPaint != null) {
			// End of block
			canvas.drawRect(Rect.fromLTRB(0, y0, size.width, size.height), lastPaint);
		}
		canvas.restore();
	}
	
	@override
	bool shouldRepaint(_ThreadScrollbarCustomPainter oldDelegate) {	
		return
			!setEquals(youIds, oldDelegate.youIds) ||
			!setEquals(replyIdsToYou, oldDelegate.replyIdsToYou) ||
			!mapEquals(highlightedIds, oldDelegate.highlightedIds) ||
			!setEquals(hotIds, oldDelegate.hotIds) ||
			!listEquals(items, oldDelegate.items) ||
			theme != oldDelegate.theme;
	}
}
