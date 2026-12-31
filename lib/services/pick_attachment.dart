import 'dart:io';

import 'package:auto_size_text/auto_size_text.dart';
import 'package:chan/models/attachment.dart';
import 'package:chan/pages/gallery.dart';
import 'package:chan/pages/overscroll_modal.dart';
import 'package:chan/pages/web_image_picker.dart';
import 'package:chan/services/apple.dart';
import 'package:chan/services/filtering.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/soundposts.dart';
import 'package:chan/services/storage.dart';
import 'package:chan/services/streaming_mp4.dart';
import 'package:chan/services/theme.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/adaptive.dart';
import 'package:chan/widgets/attachment_thumbnail.dart';
import 'package:chan/widgets/attachment_viewer.dart';
import 'package:chan/widgets/cupertino_inkwell.dart';
import 'package:chan/widgets/media_thumbnail.dart';
import 'package:chan/widgets/util.dart';
import 'package:chan/services/clipboard_image.dart';
import 'package:dio/dio.dart';
import 'package:extended_image/extended_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart' hide WeakMap;
import 'package:flutter/material.dart' hide WeakMap;
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:weak_map/weak_map.dart';

final List<String> receivedFilePaths = [];
final attachmentSourceNotifier = EasyListenable();

final supportedFileExtensions = [
	'.jpg', '.jpeg', '.png', '.gif', '.webm',
	'.heic', '.avif', '.webp',
	'.mp4', '.mov', '.m4v', '.mkv', '.mpeg', '.avi', '.3gp', '.m2ts'
];

final _timestampedFilePattern = RegExp(r'^(.*)-\d{10,}(\.[^.]+)$');

Future<String?> _stripFileTimestamp(String? path) async {
	if (!Platform.isIOS) {
		// Seems to only affect iOS
		return path;
	}
	if (path == null) {
		return null;
	}
	final match = _timestampedFilePattern.firstMatch(path);
	if (match == null) {
		// No timestamp
		return path;
	}
	// Assuming ownership of file
	final dest = '${match.group(1)}${match.group(2)}';
	final stat = await File(path).stat();
	if (stat.type == FileSystemEntityType.directory) {
		if (await Directory(dest).exists()) {
			await Directory(dest).delete(recursive: true);
		}
		await Directory(path).rename(dest);
	}
	else {
		await File(path).rename(dest);
	}
	return dest;
}

Future<String?> _copyFileToSafeLocation(String? path) async {
	if (path == null) {
		return null;
	}
	final parent = await Persistence.createInboxDirectory();
	final destPath = parent.child(FileBasename.get(path));
	final stat = await File(path).stat();
	if (stat.type == FileSystemEntityType.directory) {
		if (await Directory(destPath).exists()) {
			await Directory(destPath).delete(recursive: true);
		}
		await Directory(path).copy(destPath);
	}
	else {
		await File(path).copy(destPath);
	}
	return destPath;
}

Future<File?> downloadTemporaryFile({
	required BuildContext context,
	required Uri url
}) async {
	final client =
		ImageboardRegistry.instance.imageboards.tryFirstWhere((i) => i.site.imageUrl == url.host)?.site.client ??
		context.read<ImageboardSite?>()?.client ??
		Settings.instance.client;
	final filename = url.pathSegments.tryLast;
	return await modalLoad(context, 'Downloading...', (controller) async {
		final alreadyCached = await AttachmentCache.find(AttachmentCache.url(url.toString())) ??
			await getCachedImageFile(url.toString());
		if (alreadyCached != null) {
			return alreadyCached;
		}
		final dir = await Persistence.createInboxDirectory();
		final String path;
		if (filename == null || filename.isEmpty) {
			path = dir.child('download');
		}
		else {
			path = dir.child(FileBasename.get(filename));
		}
		try {
			final response = await client.downloadUri(url, path, onReceiveProgress: (received, total) {
				if (total > 0) {
					controller.progress.value = ('${formatFilesize(received)} / ${formatFilesize(total)}', received / total);
				}
				else {
					controller.progress.value = ('', null);
				}
			}, cancelToken: controller.cancelToken);
			if (filename == null || !filename.contains('.')) {
				// No clear filename with extension from URL
				final ext = response.headers.value(Headers.contentTypeHeader)?.split('/').tryLast;
				if (ext != null) {
					// We can use MIME
					return await File(path).rename('$path.$ext');
				}
				// IDK good luck lol
			}
			return File(path);
		}
		on DioError catch (e) {
			if (e.type == DioErrorType.cancel) {
				// User cancelled, don't throw
				return null;
			}
			// Else it is a normal error
			rethrow;
		}
	}, cancellable: true, wait: const Duration(milliseconds: 50));
}

class PickedFile {
	final String path;
	final String? overrideFilenameWithoutExtension;
	const PickedFile(this.path, {this.overrideFilenameWithoutExtension});

	@override
	String toString() => 'PickedFile($path${overrideFilenameWithoutExtension == null ? null : ', overrideFilenameWithoutExtension: $overrideFilenameWithoutExtension'})';
}

class AttachmentPickingSource {
	final String name;
	final IconData icon;
	final Future<List<PickedFile>> Function(BuildContext context, bool allowMultiple) pick;
	final Future<void> Function(BuildContext context)? onLongPress;
	final double iconSizeMultiplier;

	const AttachmentPickingSource({
		required this.name,
		required this.icon,
		required this.pick,
		this.onLongPress,
		this.iconSizeMultiplier = 1
	});
}

Future<String?> chooseAndroidPicker(BuildContext context) async {
	if (!Platform.isAndroid) {
		return '';
	}
	final list = await getPickerList();
	if (list.isEmpty) {
		// Use default
		return '';
	}
	if (list.length == 1) {
		return list.single.package;
	}
	if (context.mounted) {
		return await showAdaptiveModalPopup<String>(
			context: context,
			builder: (context) => AdaptiveActionSheet(
				title: const Text('Choose gallery picker'),
				actions: list.map((intent) => AdaptiveActionSheetAction(
						onPressed: () => Navigator.pop(context, intent.package),
						trailing: switch (intent.icon) {
							ImageProvider image => Image(
								image: image,
								width: 30,
								height: 30
							),
							null => null
						},
						child: Text(intent.label)
				)).toList(),
				cancelButton: AdaptiveActionSheetAction(
					child: const Text('Cancel'),
					onPressed: () => Navigator.pop(context)
				)
			)
		);
	}
	return null;
}

Future<List<PickedFile>> _galleryPicker(BuildContext context, bool allowMultiple) async {
	String? androidPackage;
	if (Platform.isAndroid) {
		try {
			androidPackage = Settings.instance.androidGalleryPicker ??= await chooseAndroidPicker(context);
			if (androidPackage == null) {
				// User cancelled
				return [];
			}
		}
		catch (e, st) {
			// Who knows what could go wrong here. Don't break the picker, just fallback to default picker (null)
			Future.error(e, st); // crashlytics
		}
	}
	try {
		final result = await FilePicker.platform.pickFiles(
			type: FileType.media,
			compressionQuality: 0,
			allowCompression: false,
			allowMultiple: allowMultiple,
			androidPackage: androidPackage?.nonEmptyOrNull
		);
		return (await Future.wait((result?.files ?? []).map((file) async {
			final path = await _stripFileTimestamp(file.path);
			return _copyFileToSafeLocation(path);
		}))).whereNotNull.map((path) => PickedFile(path)).toList();
	}
	on PlatformException catch (e) {
		if (e.code == 'invalid_format_type' && (androidPackage?.isNotEmpty ?? false) && context.mounted) {
			// Probably they uninstalled their old picker
			showToast(
				context: context,
				message: 'Previous picker unavailable',
				icon: Adaptive.icons.photo
			);
			// Try again without a default
			Settings.instance.androidGalleryPicker = null;
			return await _galleryPicker(context, allowMultiple);
		}
		rethrow;
	}
}

class SavedAttachmentsModal extends StatefulWidget {
	const SavedAttachmentsModal({super.key});
	@override
	createState() => _SavedAttachmentsModalState();
}

class _SavedAttachmentsModalState extends State<SavedAttachmentsModal> {
	final _overscrollModalPageKey = GlobalKey<OverscrollModalPageState>(debugLabel: '_SavedAttachmentsModalState._overscrollModalPageKey');
	bool _searchTapped = false;
	late final FocusNode _searchFocusNode;
	late final TextEditingController _searchController;
	late final List<ImageboardScoped<SavedAttachment>> allSavedAttachments;
	final WeakMap<ImageboardScoped<SavedAttachment>, String?> _searchStrings = WeakMap();

	@override
	void initState() {
		super.initState();
		_searchFocusNode = FocusNode();
		_searchController = TextEditingController();
		allSavedAttachments = ImageboardRegistry.instance.imageboardsIncludingDev.expand((i) => i.persistence.savedAttachments.values.map((a) => i.scope(a))).toList();
		allSavedAttachments.sort((a, b) => b.item.savedTime.compareTo(a.item.savedTime));
	}

	void _focusSearch() {
		_searchFocusNode.requestFocus();
		_searchTapped = true;
		setState(() {});
	}

	void closeSearch() {
		_searchFocusNode.unfocus();
		_searchController.clear();
		setState(() {
			_searchTapped = false;
		});
	}

	bool _matchesSearchFilter(ImageboardScoped<SavedAttachment> item, RegExp query) {
		return (_searchStrings[item] ??= [
			item.imageboard.key,
			// Include the slashes
			item.imageboard.site.formatBoardName(item.item.attachment.board),
			...allPatternFields.tryMap(item.item.getFilterFieldText),
		].join(' ')).contains(query);
	}

	@override
	Widget build(BuildContext context) {
		final List<ImageboardScoped<SavedAttachment>> savedAttachments;
		if (_searchController.text.isNotEmpty) {
			final queryPattern = RegExp(RegExp.escape(_searchController.text), caseSensitive: false);
			savedAttachments = allSavedAttachments.where((a) => _matchesSearchFilter(a, queryPattern)).toList();
		}
		else {
			savedAttachments = allSavedAttachments;
		}
		return OverscrollModalPage.sliver(
			key: _overscrollModalPageKey,
			sliver: DecoratedSliver(
				decoration: BoxDecoration(
					color: ChanceTheme.backgroundColorOf(context)
				),
				sliver: SliverMainAxisGroup(
					slivers: [
						SliverToBoxAdapter(
							child: Padding(
								padding: const EdgeInsets.all(16),
								child: Row(
									mainAxisSize: MainAxisSize.min,
									children: [
										Expanded(
											child: Center(
												child: AdaptiveSearchTextField(
													onTap: () {
														setState(() {
															_searchTapped = true;
														});
													},
													onChanged: (searchText) {
														setState(() {});
													},
													onSubmitted: (_) {
														final isHardwareKeyboard = MediaQueryData.fromView(View.of(context)).viewInsets.bottom <= 100;
														if (isHardwareKeyboard) {
															// Stay focused, usually it will clear to close keyboard (show more items)
															Future.microtask(_focusSearch);
														}
													},
													controller: _searchController,
													enableIMEPersonalizedLearning: Settings.enableIMEPersonalizedLearningSetting.watch(context),
													autocorrect: false,
													focusNode: _searchFocusNode,
													placeholder: 'Search saved attachments',
													smartQuotesType: SmartQuotesType.disabled,
													smartDashesType: SmartDashesType.disabled
												)
											),
										),
										if (_searchTapped) CupertinoButton(
											padding: const EdgeInsets.only(left: 8),
											minimumSize: Size.zero,
											onPressed: closeSearch,
											child: const Text('Cancel')
										)
									]
								)
							)
						),
						if (savedAttachments.isEmpty) const SliverToBoxAdapter(
							child: SizedBox(
								height: 100,
								child: Center(
									child: Text('Nothing to see here')
								)
							)
						),
						SliverPadding(
							padding: const EdgeInsets.all(16),
							sliver: SliverGrid.builder(
								gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
									maxCrossAxisExtent: 100,
									mainAxisSpacing: 16,
									crossAxisSpacing: 16,
									childAspectRatio: 1
								),
								findChildIndexCallback: (key) {
									if (key case ValueKey(value: ImageboardScoped<SavedAttachment> a)) {
										final matchedIndex = savedAttachments.indexOf(a);
										if (matchedIndex >= 0) {
											return matchedIndex;
										}
									}
									return null;
								},
								addAutomaticKeepAlives: false,
								addRepaintBoundaries: false,
								itemCount: savedAttachments.length,
								itemBuilder: (context, i) {
									final attachment = savedAttachments[i];
									return GestureDetector(
										key: ValueKey(attachment),
										onLongPress: () {
											showGalleryPretagged(
												initialAttachment: TaggedAttachment(
													imageboard: attachment.imageboard,
													semanticParentIds: [-999],
													attachment: attachment.item.attachment,
													postId: 0
												),
												context: context,
												attachments: savedAttachments.map((a) => TaggedAttachment(
													imageboard: a.imageboard,
													semanticParentIds: [-999],
													attachment: a.item.attachment,
													postId: 0
												)).toList(),
												overrideSources: {
													for (final l in savedAttachments)
														l.item.attachment: l.item.file.uri
												},
												onChange: (a) {
													_overscrollModalPageKey.currentState!.animateToProportion(savedAttachments.indexWhere((s) => s.item.attachment == a.attachment) / savedAttachments.length);
												},
												heroOtherEndIsBoxFitCover: false
											);
										},
										child: CupertinoInkwell(
											padding: EdgeInsets.zero,
											onPressed: () {
												Navigator.of(context).pop(PickedFile(
													attachment.item.file.path,
													overrideFilenameWithoutExtension: attachment.item.overrideFilenameWithoutExtension ?? attachment.item.attachment.filename.beforeLast('.')
												));
											},
											child: ClipRRect(
												borderRadius: BorderRadius.circular(8),
												child: Hero(
													tag: TaggedAttachment(
														imageboard: attachment.imageboard,
														attachment: attachment.item.attachment,
														semanticParentIds: [-999],
														postId: 0
													),
													child: MediaThumbnail(
														uri: attachment.item.file.uri,
														fit: BoxFit.contain
													),
													flightShuttleBuilder: (context, animation, direction, fromContext, toContext) {
														return (direction == HeroFlightDirection.push ? fromContext.widget as Hero : toContext.widget as Hero).child;
													},
													createRectTween: (startRect, endRect) {
														if (startRect != null && endRect != null) {
															if (attachment.item.attachment.type == AttachmentType.image) {
																// Need to deflate the original startRect because it has inbuilt layoutInsets
																// This SavedAttachmentThumbnail will always fill its size
																final rootPadding = MediaQueryData.fromView(View.of(context)).padding - sumAdditionalSafeAreaInsets();
																startRect = rootPadding.deflateRect(startRect);
															}
														}
														return CurvedRectTween(curve: Curves.ease, begin: startRect, end: endRect);
													}
												)
											)
										)
									);
								}
							)
						)
					]
				)
			)
		);
	}

	@override
	void dispose() {
		super.dispose();
		_searchController.dispose();
		_searchFocusNode.dispose();
	}
}

Future<T?> _offlinePicker<T>(BuildContext context, String title, Widget sliver) {
	return Navigator.of(context).push<T>(TransparentRoute(
		builder: (context) => OverscrollModalPage.sliver(
			sliver: DecoratedSliver(
				decoration: BoxDecoration(color: ChanceTheme.backgroundColorOf(context)),
				sliver: SliverPadding(
					padding: const EdgeInsets.all(16),
					sliver: SliverMainAxisGroup(
						slivers: [
							SliverToBoxAdapter(
								child: Center(
									child: Text(title, style: const TextStyle(fontWeight: FontWeight.bold))
								)
							),
							SliverPadding(
								padding: const EdgeInsets.only(top: 16),
								sliver: sliver
							)
						]
					)
				)
			)
		)
	));
}

Future<PickedFile?> _pickOfflineFile(BuildContext context, PersistentThreadState state, String title) async {
	final offlineThreadDirectory = AttachmentCache.offline.dir(state.boxKey);
	final thread = await state.getThread();
	final files = <PickedFile>[];
	if (thread != null) {
		final imageboardKey = state.imageboardKey;
		final attachments = {
			for (final attachment in thread.attachments) AttachmentCache.target(imageboardKey, attachment): attachment,
			for (final post in thread.posts_)
				for (final attachment in post.attachments_) AttachmentCache.target(imageboardKey, attachment): attachment
		};
		for (final entry in attachments.entries) {
			final attachment = entry.value;
			final soundpost = attachment.soundSource != null;
			for (final target in [
				if (!soundpost) entry.key,
				if (StreamingMP4Conversion.target(imageboardKey, attachment) case final converted?) converted,
				if (soundpost) entry.key
			]) {
				final file = offlineThreadDirectory.file(target.filename);
				if (supportedFileExtensions.contains(file.extensionWithDot?.toLowerCase()) && await file.exists()) {
					files.add(PickedFile(file.path, overrideFilenameWithoutExtension: attachment.filename.beforeLast('.')));
					break;
				}
			}
		}
	}
	if (!context.mounted) {
		return null;
	}
	if (files.isEmpty) {
		return _offlinePicker<PickedFile>(context, title, const SliverToBoxAdapter(
			child: Center(child: Text('No attachments'))
		));
	}
	return _offlinePicker<PickedFile>(context, title, SliverGrid.builder(
		gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
			maxCrossAxisExtent: 100,
			mainAxisSpacing: 16,
			crossAxisSpacing: 16
		),
		itemCount: files.length,
		itemBuilder: (context, i) {
			final file = files[i];
			return CupertinoInkwell(
				padding: EdgeInsets.zero,
				onPressed: () => Navigator.pop(context, file),
				child: ClipRRect(
					borderRadius: BorderRadius.circular(8),
					child: MediaThumbnail(uri: Uri.file(file.path), fit: BoxFit.contain)
				)
			);
		}
	));
}

Future<List<PickedFile>> _pickOfflineThread(BuildContext context, bool allowMultiple) async {
	final threads = Persistence.sharedThreadStateBox.values.where((s) => s.keepMediaOffline).toList()
		..sort((a, b) => b.lastOpenedTime.compareTo(a.lastOpenedTime));
	if (threads.isEmpty) {
		await _offlinePicker(context, 'Offline Threads', const SliverToBoxAdapter(
			child: Center(child: Text('No offline threads'))
		));
		return [];
	}
	final picked = await _offlinePicker<PickedFile>(context, 'Offline Threads', SliverList.builder(
		itemCount: threads.length,
		itemBuilder: (context, i) {
			final state = threads[i];
			final label = '${state.imageboard?.site.name ?? state.imageboardKey} /${state.board}/${state.id}';
			return FutureBuilder(
				future: state.getThread(),
				builder: (context, snapshot) {
					final thread = snapshot.data;
					final title = thread?.title?.nonEmptyOrNull ?? thread?.posts_.tryFirst?.buildText().nonEmptyOrNull;
					return CupertinoInkwell(
						onPressed: () async {
							final file = await _pickOfflineFile(context, state, label);
							if (file == null || !context.mounted) {
								return;
							}
							Navigator.pop(context, file);
						},
						child: Row(
							children: [
								Expanded(
									child: Column(
										crossAxisAlignment: CrossAxisAlignment.start,
										children: [
											if (title != null)
												Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
											Text(label)
										]
									)
								),
								const Icon(CupertinoIcons.chevron_right)
							]
						)
					);
				}
			);
		}
	));
	return [
		if (picked != null) picked
	];
}

List<AttachmentPickingSource> getAttachmentSources({
	required bool includeClipboard
}) {
	final gallery = AttachmentPickingSource(
		name: 'Gallery',
		icon: Adaptive.icons.photo,
		pick: _galleryPicker,
		onLongPress: Platform.isAndroid ? (context) async {
			final choice = await chooseAndroidPicker(context);
			if (choice != null) {
				Settings.instance.androidGalleryPicker = choice;
				if (context.mounted) {
					showToast(
						context: context,
						icon: Adaptive.icons.photo,
						message: 'Media picker chosen'
					);
				}
			}
		} : null
	);
	final picker = ImagePicker();
	final camera = AttachmentPickingSource(
		name: 'Camera',
		icon: CupertinoIcons.camera,
		pick: (context, allowMultiple) async {
			final video = await showAdaptiveDialog<bool>(
				context: context,
				barrierDismissible: true,
				builder: (context) => AdaptiveAlertDialog(
					title: const Text('Which mode?'),
					actions: {
						false: 'Photo',
						true: 'Video',
						null: 'Cancel'
					}.entries.map((e) => AdaptiveDialogAction(
						onPressed: () => Navigator.pop(context, e.key),
						child: Text(e.value)
					)).toList()
				)
			);
			if (video == null) {
				return [];
			}
			final file = await (video ?
				picker.pickVideo(source: ImageSource.camera) :
				picker.pickImage(source: ImageSource.camera))
				.then((x) => _copyFileToSafeLocation(x?.path));
			if (file == null) {
				return [];
			}
			return [PickedFile(file)];
		}
	);
	final web = AttachmentPickingSource(
		name: 'Web',
		icon: CupertinoIcons.globe,
		pick: (context, allowMultiple) => Navigator.of(context, rootNavigator: true).push<File>(CupertinoModalPopupRoute(
			builder: (_) => const WebImagePickerPage()
		)).then((x) {
			if (x == null) {
				return [];
			}
			return [PickedFile(x.path)];
		})
	);
	final file = AttachmentPickingSource(
		name: 'File',
		icon: CupertinoIcons.folder,
		pick: (context, allowMultiple) => FilePicker.platform.pickFiles(
			type: FileType.any,
			compressionQuality: 0,
			allowCompression: false,
			allowMultiple: allowMultiple
		).then((x) async {
			return (await Future.wait((x?.files ?? []).map((file) {
				return _copyFileToSafeLocation(file.path);
			}))).whereNotNull.map((path) => PickedFile(path)).toList();
		})
	);
	final clipboard = AttachmentPickingSource(
		name: 'Clipboard',
		icon: CupertinoIcons.doc_on_clipboard,
		pick: (context, allowMultiple) => getClipboardImageAsFile(context).then((x) {
			if (x == null) {
				if (context.mounted) {
					showToast(
						context: context,
						message: 'No image in clipboard',
						icon: CupertinoIcons.xmark
					);
				}
				return [];
			}
			return [PickedFile(x.path)];
		})
	);
	final anySaved = ImageboardRegistry.instance.imageboards.any((i) => i.persistence.savedAttachments.isNotEmpty);
	final saved = AttachmentPickingSource(
		name: 'Saved Attachments',
		icon: Adaptive.icons.bookmark,
		pick: (context, allowMultiple) async {
			final x = await Navigator.of(context).push<PickedFile>(TransparentRoute(
				builder: (context) => const SavedAttachmentsModal()
			));
			if (x == null) {
				return [];
			}
			return [x];
		}
	);
	final anyOffline = Persistence.sharedThreadStateBox.values.any((s) => s.keepMediaOffline);
	const offline = AttachmentPickingSource(
		name: 'Offline Threads',
		icon: CupertinoIcons.tray_arrow_down,
		pick: _pickOfflineThread
	);
	if (Platform.isIOS) {
		return [
			if (anySaved) saved,
			if (anyOffline) offline,
			gallery,
			file,
			web,
			if (!isOnMac) ...[
				camera,
			],
			if (includeClipboard) clipboard,
		];
	}
	else if (Platform.isAndroid) {
		return [
			if (anySaved) saved,
			if (anyOffline) offline,
			gallery,
			file,
			if (includeClipboard) clipboard,
			web,
			camera,
		];
	}
	else {
		return [
			if (anyOffline) offline,
			file
		];
	}
}

Future<List<PickedFile>> pickAttachment({
	required BuildContext context,
	required bool allowMultiple
}) async {
	final sources = getAttachmentSources(includeClipboard: true);
	bool loadingPick = false;
	final theme = context.read<SavedTheme>();
	final picked = await Navigator.of(context).push<List<PickedFile>>(TransparentRoute(
		builder: (context) => StatefulBuilder(
			builder: (context, setPickerDialogState) => OverscrollModalPage(
				child: Container(
					width: double.infinity,
					padding: const EdgeInsets.all(16),
					color: theme.backgroundColor,
					child: Stack(
						children: [
							GridView.builder(
								gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
									maxCrossAxisExtent: 100,
									mainAxisSpacing: 16,
									crossAxisSpacing: 16,
									childAspectRatio: 1
								),
								addAutomaticKeepAlives: false,
								addRepaintBoundaries: false,
								shrinkWrap: true,
								physics: const NeverScrollableScrollPhysics(),
								itemCount: sources.length + receivedFilePaths.length,
								itemBuilder: (context, i) {
									if (i < sources.length) {
										final entry = sources[i];
										return GestureDetector(
											onLongPress: entry.onLongPress?.bind1(context),
											onTap: () async {
												loadingPick = true;
												setPickerDialogState(() {});
												try {
													final files = await entry.pick(context, allowMultiple);
													loadingPick = false;
													setPickerDialogState(() {});
													if (files.isNotEmpty && context.mounted) {
														Navigator.of(context).pop<List<PickedFile>>(files);
													}
												}
												catch (e, st) {
													if (context.mounted) {
														alertError(context, e, st);
													}
													loadingPick = false;
													setPickerDialogState(() {});
												}
											},
											child: Container(
												decoration: BoxDecoration(
													color: theme.primaryColor,
													borderRadius: BorderRadius.circular(8)
												),
												padding: const EdgeInsets.all(8),
												child: Column(
													mainAxisAlignment: MainAxisAlignment.center,
													children: [
														Expanded(
															child: Center(
																child: Transform.scale(
																	scale: entry.iconSizeMultiplier,
																	child: Icon(entry.icon, size: 40, color: theme.backgroundColor)
																)
															)
														),
														Expanded(
															child: Center(
																child: AutoSizeText(entry.name, minFontSize: 5, style: TextStyle(color: theme.backgroundColor), textAlign: TextAlign.center)
															)
														)
													]
												)
											)
										);
									}
									else {
										// Reverse order
										final path = receivedFilePaths[(receivedFilePaths.length - 1) - (i - sources.length)];
										final file = File(path);
										return GestureDetector(
											onTap: () {
												Navigator.of(context).pop<List<PickedFile>>([PickedFile(path)]);
											},
											onLongPress: () async {
												if (await confirm(context, 'Remove received file?')) {
													receivedFilePaths.remove(path);
													setPickerDialogState(() {});
												}
											},
											child: ClipRRect(
												borderRadius: BorderRadius.circular(8),
												child: MediaThumbnail(uri: file.uri, fit: BoxFit.cover)
											)
										);
									}
								}
							),
							if (loadingPick) Positioned.fill(
								child: Container(
									color: theme.backgroundColor.withValues(alpha: 0.5),
									child: const CircularProgressIndicator.adaptive()
								)
							)
						]
					)
				)
			)
		)
	));
	return picked ?? [];
}
