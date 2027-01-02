import 'package:chan/main.dart';
import 'package:chan/models/board.dart';
import 'package:chan/models/post.dart';
import 'package:chan/models/thread.dart';
import 'package:chan/pages/board_switcher.dart';
import 'package:chan/pages/gallery.dart';
import 'package:chan/pages/master_detail.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/post_selection.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/theme.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/adaptive.dart';
import 'package:chan/widgets/attachment_thumbnail.dart';
import 'package:chan/widgets/context_menu.dart';
import 'package:chan/widgets/imageboard_icon.dart';
import 'package:chan/widgets/imageboard_scope.dart';
import 'package:chan/widgets/post_row.dart';
import 'package:chan/widgets/post_spans.dart';
import 'package:chan/widgets/refreshable_list.dart';
import 'package:chan/widgets/thread_row.dart';
import 'package:chan/widgets/util.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

class HistorySearchResult {
	final Thread thread;
	final Post? post;
	HistorySearchResult(this.thread, [this.post]);

	ThreadOrPostIdentifier get identifier => post?.identifier.threadOrPostId ?? thread.identifier.threadOrPostIdentifier;

	@override toString() => 'HistorySearchResult(thread: $thread, post: $post)';
}

enum _FilterYourPostsOnly {
	everything,
	yourPosts,
	notYourPosts,
	repliesToYourPosts
}

extension _Comparison on DateTime {
	bool operator >= (DateTime other) {
		return !(isBefore(other));
	}
	bool operator <= (DateTime other) {
		return !(isAfter(other));
	}
}


class HistorySearchPage extends StatefulWidget {
	final String initialQuery;
	final ImageboardScoped<ThreadOrPostIdentifier>? selectedResult;
	final ValueChanged<ImageboardScoped<ThreadOrPostIdentifier>?> onResultSelected;
	final bool initialWatchedThreadsOnly;
	final bool initialSavedThreadsOnly;
	final bool initialYourPostsOnly;

	const HistorySearchPage({
		required this.initialQuery,
		required this.selectedResult,
		required this.onResultSelected,
		this.initialWatchedThreadsOnly = false,
		this.initialSavedThreadsOnly = false,
		this.initialYourPostsOnly = false,
		super.key
	});

	@override
	createState() => _HistorySearchPageState();
}

class _HistorySearchPageState extends State<HistorySearchPage> {
	String _query = '';
	String _username = '';
	bool _exactMatch = false;
	RegExp get _queryRegex {
		if (_exactMatch) {
			return RegExp(RegExp.escape(_query), caseSensitive: false);
		}
		return RegExp('(?:${RegExp.escape(_query).replaceAll(' ', ')|(?:')})', caseSensitive: false);
	}
	int numer = 0;
	int denom = 1;
	bool _scanningPhase = false;
	List<ImageboardScoped<HistorySearchResult>>? results;
	ImageboardScoped<ImageboardBoard>? _filterBoard;
	DateTime? _filterDateStart;
	DateTime? _filterDateEnd;
	bool? _filterHasAttachment;
	bool? _filterContainsLink;
	bool? _filterIsThread;
	bool? _filterWatchedThreadsOnly;
	bool? _filterDownloadedThreadsOnly;
	bool? _filterSavedThreadsOnly;
	_FilterYourPostsOnly _filterYourPostsOnly = _FilterYourPostsOnly.everything;
	late final RefreshableListController<ImageboardScoped<HistorySearchResult>> _listController;

	@override
	void initState() {
		super.initState();
		_query = widget.initialQuery;
		_listController = RefreshableListController();
		if (widget.initialWatchedThreadsOnly) {
			_filterWatchedThreadsOnly = true;
		}
		if (widget.initialSavedThreadsOnly) {
			_filterSavedThreadsOnly = true;
		}
		if (widget.initialYourPostsOnly) {
			_filterYourPostsOnly = _FilterYourPostsOnly.yourPosts;
		}
		if (widget.initialQuery.isEmpty) {
			results = [];
			Future.microtask(_editQuery);
		}
		else {
			_runQuery();
		}
	}

	static void _sort(List<ImageboardScoped<HistorySearchResult>> list) {
		list.sort((a, b) => (b.item.post?.time ?? b.item.thread.time).compareTo(a.item.post?.time ?? a.item.thread.time));
	}

	Future<void> _runQuery() async {
		final theseResults = <ImageboardScoped<HistorySearchResult>>[];
		final firstPass = <ImageboardScoped<BoardKey>, List<PersistentThreadState>>{};
		for (final threadState in Persistence.sharedThreadStateBox.values) {
			final imageboard = threadState.imageboard;
			if (imageboard == null ||
			    !(threadState.showInHistory ?? false) ||
					!threadState.isThreadCached ||
					!mounted ||
					(_filterBoard != null &&
					(_filterBoard!.imageboard != threadState.imageboard ||
						(_filterBoard!.item.name.isNotEmpty && _filterBoard!.item.name != threadState.board))) ||
						switch (_filterWatchedThreadsOnly) {
							null => false,
							true => threadState.threadWatch == null,
							false => threadState.threadWatch != null
						} ||
						((_filterDownloadedThreadsOnly ?? threadState.keepMediaOffline) != threadState.keepMediaOffline) ||
						switch (_filterSavedThreadsOnly) {
							null => false,
							true => threadState.savedTime == null,
							false => threadState.savedTime != null
						} ||
						switch (_filterYourPostsOnly) {
							_FilterYourPostsOnly.everything || _FilterYourPostsOnly.notYourPosts => false,
							_FilterYourPostsOnly.yourPosts || _FilterYourPostsOnly.repliesToYourPosts => threadState.youIds.isEmpty
						}) {
				continue;
			}
			(firstPass[imageboard.scope(BoardKey(threadState.board))] ??= []).add(threadState);
		}
		final filterDateStart = _filterDateStart;
		final filterDateEnd = _filterDateEnd;
		if (filterDateStart != null || filterDateEnd != null) {
			// Need all lists oldest->newest thread
			for (final list in firstPass.values) {
				list.sort((a, b) => a.id.compareTo(b.id));
			}
			_scanningPhase = true;
			denom = (filterDateStart != null ? firstPass.length : 0) + (filterDateEnd != null ? firstPass.length : 0);
		}
		else {
			denom = 1;
		}
		numer = 0;
		setState(() {});
		if (filterDateStart != null) {
			for (final future in firstPass.entries.toList(growable: false).map((e) async {
				if (!mounted) return;
				final startIndex = await e.value.binarySearchFirstIndexWhereAsync((ts) async {
					final thread = await ts.getThread();
					return thread!.time >= filterDateStart;
				});
				if (startIndex == -1) {
					// No matches
					e.value.clear();
				}
				else {
					e.value.removeRange(0, startIndex);
				}
			})) {
				await future;
				if (!mounted) return;
				setState(() {
					numer++;
				});
			}
		}
		if (filterDateEnd != null) {
			for (final future in firstPass.entries.toList(growable: false).map((e) async {
				if (!mounted || e.value.isEmpty) {
					return;
				}
				final endIndex = await e.value.binarySearchLastIndexWhereAsync((ts) async {
					final thread = await ts.getThread();
					return thread!.time <= filterDateEnd;
				});
				if (endIndex == -1) {
					// No matches
					e.value.clear();
				}
				else {
					e.value.removeRange(endIndex + 1, e.value.length);
				}
			})) {
				await future;
				if (!mounted) return;
				setState(() {
					numer++;
				});
			}
		}
		numer = 0;
		denom = firstPass.values.fold(0, (t, l) => t + l.length);
		_scanningPhase = false;
		setState(() {});
		final queryParts =
				_exactMatch
					? [RegExp(RegExp.escape(_query), caseSensitive: false)]
					: _query.split(' ').map((q) => RegExp(RegExp.escape(q), caseSensitive: false));
		final username = _username.toLowerCase();
		for (final future in firstPass.values.expand((l) => l).map((threadState) async {
			if (!mounted) return;
			final thread = await threadState.getThread();
			if (!mounted) return;
			if (thread != null) {
				for (final post in thread.posts) {
					if (post.isStub || post.isPageStub) {
						continue;
					}
					if (_filterIsThread != null && _filterIsThread != (post.id == thread.id)) {
						continue;
					}
					if (_filterHasAttachment != null && _filterHasAttachment != post.attachments.isNotEmpty) {
						continue;
					}
					if (filterDateStart != null && filterDateStart.isAfter(post.time)) {
						continue;
					}
					if (filterDateEnd != null && filterDateEnd.isBefore(post.time)) {
						continue;
					}
					if (_filterYourPostsOnly == _FilterYourPostsOnly.yourPosts || _filterYourPostsOnly == _FilterYourPostsOnly.notYourPosts) {
						final isYou = threadState.youIds.contains(post.id);
						if ((_filterYourPostsOnly == _FilterYourPostsOnly.yourPosts) != isYou) {
							continue;
						}
					}
					if (_filterYourPostsOnly == _FilterYourPostsOnly.repliesToYourPosts && !threadState.youIds.any(post.repliedToIds.contains)) {
						continue;
					}
					if (username.isNotEmpty && !(post.name.length >= username.length && post.name.toLowerCase().contains(username))) {
						continue;
					}
					if (
						_query.isNotEmpty &&
						!queryParts.every((query) => post.buildText().contains(query)) &&
						!(post.threadId == post.id && queryParts.every((query) => thread.title?.contains(query) == true))
					) {
						continue;
					}
					if (_filterContainsLink != null && _filterContainsLink != post.containsLink) {
						continue;
					}
					if (post.id == thread.id) {
						theseResults.add(threadState.imageboard!.scope(HistorySearchResult(thread, null)));
					}
					else {
						theseResults.add(threadState.imageboard!.scope(HistorySearchResult(thread, post)));
					}
				}
			}
			if (!mounted) return;
		})) {
			await future;
			if (!mounted) return;
			setState(() {
				numer++;
			});
		}
		_sort(theseResults);
		results = theseResults;
		setState(() {});
	}

	Future<void> _editQuery() async {
		bool anyChange = false;
		final controller = TextEditingController(text: _query);
		final usernameController = TextEditingController(text: _username);
		await showAdaptiveModalPopup(
			context: context,
			builder: (context) => StatefulBuilder(
				builder: (context, setDialogState) => AdaptiveActionSheet(
					title: const Text('History filters'),
					message: DefaultTextStyle(
						style: DefaultTextStyle.of(context).style,
						child: Column(
							mainAxisSize: MainAxisSize.min,
							children: [
								const SizedBox(height: 16),
								Row(
									mainAxisAlignment: MainAxisAlignment.center,
									mainAxisSize: MainAxisSize.min,
									children: [
										SizedBox(
											width: 200,
											child: AdaptiveTextField(
												controller: controller,
												placeholder: 'Query',
												onChanged: (_) => anyChange = true
											)
										),
										const SizedBox(width: 8),
										AdaptiveIconButton(
											padding: EdgeInsets.zero,
											minimumSize: Size.zero,
											icon: Row(
												mainAxisSize: MainAxisSize.min,
												children: [
													Icon(
														_exactMatch ?CupertinoIcons.checkmark_square : CupertinoIcons.square
													),
													const Text('Exact')
												]
											),
											onPressed: () {
												_exactMatch = !_exactMatch;
												anyChange = true;
												setDialogState(() {});
											}
										)
									]
								),
								const SizedBox(height: 16),
								Row(
									mainAxisAlignment: MainAxisAlignment.center,
									children: [
										AdaptiveFilledButton(
											padding: const EdgeInsets.all(8),
											onPressed: () async {
												final newBoard = await Navigator.of(context).push<ImageboardScoped<ImageboardBoard>>(TransparentRoute(
													builder: (ctx) => BoardSwitcherPage(
														initialImageboardKey: _filterBoard?.imageboard.key,
														initialBoardName: _filterBoard?.item.name,
														allowPickingWholeSites: true
													)
												));
												if (newBoard != null) {
													_filterBoard = newBoard;
													setDialogState(() {});
													anyChange = true;
												}
											},
											child: Row(
												mainAxisSize: MainAxisSize.min,
												children: _filterBoard == null ? const [
													Text('Board: any')
												] : [
													if (_filterBoard?.item.name == '')
														const Text('Site: ')
													else
														const Text('Board: '),
													ImageboardIcon(
														imageboardKey: _filterBoard!.imageboard.key,
														boardName: _filterBoard!.item.name
													),
													const SizedBox(width: 8),
													if (_filterBoard?.item.name == '')
														Text(_filterBoard!.imageboard.site.name)
													else
														Text(_filterBoard!.imageboard.site.formatBoardName(_filterBoard!.item.name))
												]
											)
										),
										if (_filterBoard != null) Padding(
											padding: const EdgeInsets.only(left: 8),
											child: AdaptiveIconButton(
												onPressed: () {
													_filterBoard = null;
													anyChange = true;
													setDialogState(() {});
												},
												icon: const Icon(CupertinoIcons.xmark),
												minimumSize: Size.zero,
												padding: EdgeInsets.zero
											)
										)
									]
								),
								const SizedBox(height: 16),
								AdaptiveFilledButton(
									padding: const EdgeInsets.all(8),
									onPressed: () async {
										_filterDateStart = (await pickDate(
											context: context,
											initialDate: _filterDateStart
										))?.startOfDay;
										setDialogState(() {});
										anyChange = true;
									},
									child: Text(_filterDateStart == null ? 'Pick Start Date' : 'Start Date: ${_filterDateStart?.toISO8601Date}')
								),
								const SizedBox(height: 16),
								AdaptiveFilledButton(
									padding: const EdgeInsets.all(8),
									onPressed: () async {
										_filterDateEnd = (await pickDate(
											context: context,
											initialDate: _filterDateEnd
										))?.endOfDay;
										setDialogState(() {});
										anyChange = true;
									},
									child: Text(_filterDateEnd == null ? 'Pick End Date' : 'End Date: ${_filterDateEnd?.toISO8601Date}')
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterIsThread.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only replies'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only threads')
									},
									onValueChanged: (v) {
										_filterIsThread = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterHasAttachment.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only without attachment(s)'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only with attachment(s)')
									},
									onValueChanged: (v) {
										_filterHasAttachment = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterContainsLink.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only without link(s)'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only with link(s)')
									},
									onValueChanged: (v) {
										_filterContainsLink = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterWatchedThreadsOnly.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only unwatched threads'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only watched threads'),
									},
									onValueChanged: (v) {
										_filterWatchedThreadsOnly = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterDownloadedThreadsOnly.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only undownloaded threads'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only downloaded threads'),
									},
									onValueChanged: (v) {
										_filterDownloadedThreadsOnly = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<NullSafeOptional>(
									groupValue: _filterSavedThreadsOnly.value,
									children: const {
										NullSafeOptional.false_: (null, 'Only unsaved threads'),
										NullSafeOptional.null_: (null, 'Any'),
										NullSafeOptional.true_: (null, 'Only saved threads'),
									},
									onValueChanged: (v) {
										_filterSavedThreadsOnly = v.value;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								AdaptiveSegmentedControl<_FilterYourPostsOnly>(
									groupValue: _filterYourPostsOnly,
									children: const {
										_FilterYourPostsOnly.notYourPosts: (null, 'Only others\' posts'),
										_FilterYourPostsOnly.everything: (null, 'Any'),
										_FilterYourPostsOnly.yourPosts: (null, 'Only your posts'),
										_FilterYourPostsOnly.repliesToYourPosts: (null, 'Only replies to your posts'),
									},
									onValueChanged: (v) {
										_filterYourPostsOnly = v;
										setDialogState(() {});
										anyChange = true;
									}
								),
								const SizedBox(height: 16),
								SizedBox(
									width: 200,
									child: AdaptiveTextField(
										controller: usernameController,
										placeholder: 'Username',
										onChanged: (_) => anyChange = true
									)
								),
							]
						)
					),
					actions: [
						AdaptiveActionSheetAction(
							onPressed: () => Navigator.pop(context),
							child: const Text('Done')
						)
					]
				)
			)
		);
		_query = controller.text;
		_username = usernameController.text;
		if (anyChange || (results?.isEmpty ?? true)) {
			setState(() {
				results = null;
			});
			_runQuery();
		}
	}

	Map<TaggedAttachment, ImageboardScoped<HistorySearchResult>> _getAttachments() => {
		for (final r in _listController.items)
			for (final attachment in r.item.item.post?.attachments ?? r.item.item.thread.attachments)
				TaggedAttachment(
					imageboard: r.item.imageboard,
					attachment: attachment,
					semanticParentIds: [-11],
					postId: r.item.item.post?.id ?? r.item.item.thread.id
				): r.item
	};

	@override
	Widget build(BuildContext context) {
		final queryPattern = _queryRegex;
		final openInNewTabZone = context.watch<OpenInNewTabZone?>();
		Widget itemBuilder(BuildContext context, ImageboardScoped<HistorySearchResult> row, RefreshableListItemOptions options) {
		if (row.item.post != null) {
			return ImageboardScope(
				imageboardKey: null,
				imageboard: row.imageboard,
				child: ChangeNotifierProvider<PostSpanZoneData>(
					create: (context) => PostSpanRootZoneData(
						imageboard: row.imageboard,
						thread: row.item.thread,
						semanticRootIds: [-11],
						style: PostSpanZoneStyle.linear
					),
					builder: (context, _) => PostRow(
						post: row.item.post!,
						onThumbnailTap: (initialAttachment) {
							final attachments = _getAttachments();
							showGalleryPretagged(
								context: context,
								attachments: attachments.keys.toList(),
								threads: {
									for (final item in attachments.entries)
										item.key.attachment: item.value.imageboard.scope(item.value.item.thread)
								},
								posts: {
									for (final item in attachments.entries)
										if (item.value.item.post case Post post)
											item.key.attachment: item.value.imageboard.scope(post)
								},
								onThreadSelected: (t) {
									final x = _listController.items.firstWhere((w) => w.item.imageboard == t.imageboard && w.item.item.thread.identifier == t.item.identifier).item;
									widget.onResultSelected(x.imageboard.scope(x.item.identifier));
								},
								initialAttachment: initialAttachment,
								onChange: (attachment) {
									_listController.animateTo((p) => p.imageboard == attachment.imageboard && p.item.identifier.board.toLowerCase() == attachment.attachment.board.toLowerCase() && (p.item.post?.id ?? p.item.thread.id) == attachment.postId);
								},
								heroOtherEndIsBoxFitCover: Settings.instance.squareThumbnails
							);
						},
						showCrossThreadLabel: false,
						showBoardName: true,
						showSiteIcon: ImageboardRegistry.instance.count > 1,
						allowTappingLinks: false,
						isSelected: (context.watch<MasterDetailLocation?>()?.twoPane != false) && widget.selectedResult?.imageboard == row.imageboard && widget.selectedResult?.item == row.item.identifier,
						onTap: () {
							row.imageboard.persistence.getThreadState(row.item.identifier.thread).thread ??= row.item.thread;
							widget.onResultSelected(row.imageboard.scope(row.item.identifier));
						},
						hideThumbnails: options.hideThumbnails,
						baseOptions: PostSpanRenderOptions(
							highlightPatterns: [
								...options.highlightPatterns,
								if (_query.isNotEmpty) (queryPattern, Colors.orange)
							]
						),
					)
				)
			);
		}
		else {
			final state = row.imageboard.persistence.getThreadStateIfExists(row.item.thread.identifier);
			return ImageboardScope(
				imageboardKey: null,
				imageboard: row.imageboard,
				child: Builder(
					builder: (context) => ContextMenu(
						maxHeight: 125,
						actions: [
							if (openInNewTabZone != null) ContextMenuAction(
								child: const Text('Open in new tab'),
								trailingIcon: CupertinoIcons.rectangle_stack_badge_plus,
								onPressed: () {
									openInNewTabZone.onWantOpenThreadInNewTab(row.imageboard.key, row.item.thread.identifier);
								}
							),
							if (state != null && state.showInHistory != false) ContextMenuAction(
								child: const Text('Hide'),
								onPressed: () async {
									state.showInHistory = false;
									await state.save();
									final newResults = results!.toList();
									newResults.remove(row);
									setState(() {
										results = newResults;
									});
									if (context.mounted) {
										showUndoToast(
											context: context,
											message: 'Thread hidden from history',
											onUndo: () async {
												state.showInHistory = true;
												await state.save();
												final restoredResults = results!.toList();
												restoredResults.add(row);
												_sort(restoredResults);
												setState(() {
													results = restoredResults;
												});
											}
										);
									}
								},
								trailingIcon: CupertinoIcons.eye_slash,
								isDestructiveAction: true
							),
							if (state != null) ContextMenuAction(
								child: const Text('Delete'),
								onPressed: () async {
									final watch = state.threadWatch;
									if (watch != null) {
										await state.imageboard?.notifications.removeWatch(watch);
									}
									await state.delete();
									final newResults = results!.toList();
									newResults.remove(row);
									setState(() {
										results = newResults;
									});
									if (context.mounted) {
										showUndoToast(
											context: context,
											message: 'Thread deleted from history',
											onUndo: () async {
												await state.restore();
												if (watch != null) {
													await state.imageboard?.notifications.insertWatch(watch);
												}
												final restoredResults = results!.toList();
												restoredResults.add(row);
												_sort(restoredResults);
												setState(() {
													results = restoredResults;
												});
											}
										);
									}
								},
								trailingIcon: CupertinoIcons.trash,
								isDestructiveAction: true
							)
						],
						contextMenuBuilderBuilder: makeGeneralContextMenuBuilder,
						child: CupertinoButton(
							padding: EdgeInsets.zero,
							onPressed: () {
								row.imageboard.persistence.getThreadState(row.item.identifier.thread).thread ??= row.item.thread;
								widget.onResultSelected(row.imageboard.scope(row.item.identifier));
							},
							child: ThreadRow(
								thread: row.item.thread,
								onThumbnailTap: (attachment) {
									final attachments = _getAttachments();
									showGalleryPretagged(
										context: context,
										attachments: attachments.keys.toList(),
										initialAttachment: attachment,
										threads: {
											for (final item in attachments.entries)
												item.key.attachment: item.value.imageboard.scope(item.value.item.thread)
										},
										posts: {
											for (final item in attachments.entries)
												if (item.value.item.post case Post post)
													item.key.attachment: item.value.imageboard.scope(post)
										},
										onChange: (attachment) {
											_listController.animateTo((p) => p.imageboard == attachment.imageboard && p.item.identifier.board.toLowerCase() == attachment.attachment.board.toLowerCase() && (p.item.post?.id ?? p.item.thread.id) == attachment.postId);
										},
										heroOtherEndIsBoxFitCover: Settings.instance.squareThumbnails
									);
								},
								isSelected: (context.watch<MasterDetailLocation?>()?.twoPane != false) && widget.selectedResult?.imageboard == row.imageboard && widget.selectedResult?.item == row.item.identifier,
								showBoardName: true,
								showSiteIcon: ImageboardRegistry.instance.count > 1,
								hideThumbnails: options.hideThumbnails,
								baseOptions: PostSpanRenderOptions(
									highlightPatterns: [
										...options.highlightPatterns,
										if (_query.isNotEmpty) (queryPattern, Colors.orange)
									]
								),
							)
						)
					)
				)
			);
		}
	}
		return AdaptiveScaffold(
			bar: AdaptiveBar(
				title: FittedBox(
					fit: BoxFit.contain,
					child: Row(
						mainAxisSize: MainAxisSize.min,
						children: [
							Text('${results != null ? '${results?.length} results' : 'Searching'}${_query.isNotEmpty ? ' for "$_query"' : ''}'),
							...[
								if (_filterBoard != null) Row(
									mainAxisSize: MainAxisSize.min,
									children: [
										ImageboardIcon(
											imageboardKey: _filterBoard!.imageboard.key,
											boardName: _filterBoard!.item.name
										),
										const SizedBox(width: 8),
										if (_filterBoard!.item.name == '')
											Text(_filterBoard!.imageboard.site.name)
										else
											Text(_filterBoard!.imageboard.site.formatBoardName(_filterBoard!.item.name))
									]
								),
								if (_filterWatchedThreadsOnly == true)
									const Text('Watched Thread')
								else if (_filterWatchedThreadsOnly == false)
									const Text('Unwatched Thread'),
								if (_filterDownloadedThreadsOnly == true)
									const Text('Downloaded Thread')
								else if (_filterDownloadedThreadsOnly == false)
									const Text('Undownloaded Thread'),
								if (_filterSavedThreadsOnly == true)
									const Text('Saved Thread')
								else if (_filterSavedThreadsOnly == false)
									const Text('Unsaved Thread'),
								if (_filterYourPostsOnly == _FilterYourPostsOnly.yourPosts)
									const Text('(You)')
								else if (_filterYourPostsOnly == _FilterYourPostsOnly.notYourPosts)
									const Text('Not (You)')
								else if (_filterYourPostsOnly == _FilterYourPostsOnly.repliesToYourPosts)
									const Text('Replying to (You)'),
								if (_filterDateStart != null && _filterDateEnd != null)
									Text(_filterDateStart!.startOfDay == _filterDateEnd!.startOfDay ?
										_filterDateStart!.toISO8601Date :
										'${_filterDateStart?.toISO8601Date} -> ${_filterDateEnd?.toISO8601Date}')
								else ...[
									if (_filterDateStart != null) Text('After ${_filterDateStart?.toISO8601Date}'),
									if (_filterDateEnd != null) Text('Before ${_filterDateEnd?.toISO8601Date}')
								],
								if (_filterIsThread != null)
									_filterIsThread! ? const Text('Threads') : const Text('Replies'),
								if (_filterHasAttachment != null)
									_filterHasAttachment! ? const Text('With attachment(s)') : const Text('Without attachment(s)'),
								if (_filterContainsLink != null)
									_filterContainsLink! ? const Text('Containing link(s)') : const Text('Not containing link(s)'),
								if (_username.isNotEmpty) Text('Username: "$_username"')
							].map((child) => Container(
								margin: const EdgeInsets.only(left: 4, right: 4),
								padding: const EdgeInsets.all(4),
								decoration: BoxDecoration(
									color: ChanceTheme.primaryColorOf(context).withValues(alpha: 0.3),
									borderRadius: const BorderRadius.all(Radius.circular(4))
								),
								child: child
							))
						]
					)
				),
				actions: [
					AdaptiveIconButton(
						onPressed: _editQuery,
						icon: const Icon(CupertinoIcons.slider_horizontal_3)
					)
				]
			),
			body: (results == null) ? Center(
				child: SizedBox(
					width: 100,
					child: Column(
						mainAxisSize: MainAxisSize.min,
						children: [
							// Maintain centering
							const Text(''),
							const SizedBox(height: 8),
							ClipRRect(
								borderRadius: const BorderRadius.all(Radius.circular(8)),
								child: LinearProgressIndicator(
									value: denom == 0 ? null : numer / denom,
									backgroundColor: ChanceTheme.primaryColorOf(context).withValues(alpha: 0.3),
									color: ChanceTheme.primaryColorOf(context).withValues(alpha: _scanningPhase ? 0.5 : 1.0),
									minHeight: 8
								)
							),
							const SizedBox(height: 8),
							if (!_scanningPhase && numer > 0)
								Text('$numer / $denom', style: CommonTextStyles.tabularFigures)
							else
								// Maintain height
								const Text('')
						]
					)
				)
			) : MaybeScrollbar(
				child: RefreshableList<ImageboardScoped<HistorySearchResult>>(
					listUpdater: (_) => throw UnimplementedError(),
					id: 'historysearch',
					rebuildId: '${widget.selectedResult}',
					filterHint: 'Filter...',
					controller: _listController,
					filterableAdapter: (i) => (i.imageboard.key, (i.item.post?.isThread ?? false) ? i.item.thread : (i.item.post ?? i.item.thread)),
					initialList: results,
					disableUpdates: true,
					itemBuilder: itemBuilder
				)
			)
		);
	}

	@override
	void dispose() {
		super.dispose();
		_listController.dispose();
	}
}