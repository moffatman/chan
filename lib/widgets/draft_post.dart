
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/media.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/text_highlighting.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/post_spans.dart';
import 'package:chan/widgets/media_thumbnail.dart';
import 'package:flutter/cupertino.dart';
import 'package:provider/provider.dart';

enum DraftPostWidgetOrigin {
	none,
	inCurrentThread,
	elsewhere
}

class DraftPostWidget extends StatefulWidget {
	final Imageboard imageboard;
	final DraftPost post;
	final DraftPostWidgetOrigin origin;
	final DateTime? time;
	final int? id;

	const DraftPostWidget({
		required this.imageboard,
		required this.post,
		required this.origin,
		this.time,
		this.id,
		super.key
	});

	@override
	createState() => _DraftPostWidgetState();
}

class _DraftPostWidgetState extends State<DraftPostWidget> {
	@override
	void initState() {
		super.initState();
		widget.post.files.forEach(_scanFile);
	}

	@override
	void didUpdateWidget(DraftPostWidget oldWidget) {
		super.didUpdateWidget(oldWidget);
		widget.post.files.forEach(_scanFile);
	}

	Future<void> _scanFile(DraftPostFile file) async {
		if (file.scan != null) {
			return;
		}
		file.scan = await MediaScan.scan(Uri.file(file.path));
		if (mounted && widget.post.files.contains(file)) {
			setState(() {});
		}
	}

	Widget _buildFile(DraftPostFile file) => ClipRRect(
		borderRadius: BorderRadius.circular(8),
		child: ConstrainedBox(
			constraints: const BoxConstraints(
				maxWidth: 64,
				maxHeight: 64
			),
			child: MediaThumbnail(
				uri: Uri.file(file.path),
				scan: file.scan,
				onScan: (scan) => setState(() {
					file.scan = scan;
				}),
				fontSize: 10
			)
		)
	);

	@override
	Widget build(BuildContext context) {
		final imageboard = widget.imageboard;
		final post = widget.post;
		final origin = widget.origin;
		final thread = imageboard.persistence.getThreadStateIfExists(post.thread)?.thread;
		final isArchived = thread?.isArchived ?? false;
		String? title = (thread?.title ?? thread?.posts_.tryFirst?.buildText().nonEmptyOrNull);
		if ((title?.length ?? 0) > 25) {
			int firstSpaceBefore25 = title?.lastIndexOf(' ', 25) ?? 0;
			if (firstSpaceBefore25 < 10) {
				// Don't make it way too short
				firstSpaceBefore25 = 25;
			}
			title = '${title?.substring(0, firstSpaceBefore25)}...';
		}
		final text = Column(
			mainAxisSize: MainAxisSize.min,
			crossAxisAlignment: CrossAxisAlignment.stretch,
			children: [
				Text.rich(
					buildDraftInfoRow(
						imageboard: imageboard,
						post: post,
						settings: context.watch<Settings>(),
						theme: context.watch<SavedTheme>(),
						time: widget.time,
						id: widget.id
					)
				),
				Padding(
					padding: const EdgeInsets.only(top: 8, left: 8, right: 8),
					child: Text.rich(
						TextSpan(
							children: [
							buildHighlightedCommentTextSpan(
								text: post.text,
								site: imageboard.site
							),
							if (origin != DraftPostWidgetOrigin.none) TextSpan(
								children: [
									if (post.text.isNotEmpty) const TextSpan(text: '\n'),
									if (origin == DraftPostWidgetOrigin.inCurrentThread)
										if (post.threadId == null)
											const TextSpan(text: 'In current catalog')
										else
											const TextSpan(text: 'In current thread')
									else if (post.threadId == null)
										TextSpan(text: 'New thread on ${imageboard.site.formatBoardName(post.board)}')
									else ...[
										const TextSpan(text: 'In '),
										TextSpan(
											text: '>>>${imageboard.site.formatBoardNameWithoutTrailingSlash(post.board)}/${post.threadId}${isArchived ? ' (Archived)' : ''}',
											style: TextStyle(
												color: Settings.instance.theme.secondaryColor,
												decoration: TextDecoration.underline
											)
										),
										if (title != null) TextSpan(text: ' ($title)')
									]
								],
								style: TextStyle(color: Settings.instance.theme.primaryColorWithBrightness(0.5))
							)
						],
						style: TextStyle(color: Settings.instance.theme.primaryColor)
						)
					)
				)
			]
		);
		if (post.files.isEmpty) {
			return text;
		}
		if (post.files.trySingle case final file?) {
			return Row(
				children: [
					Padding(
						padding: const EdgeInsets.only(right: 12),
						child: _buildFile(file)
					),
					Expanded(
						child: text
					)
				]
			);
		}
		return Column(
			mainAxisSize: MainAxisSize.min,
			children: [
				Wrap(
					spacing: 12,
					runSpacing: 12,
					crossAxisAlignment: WrapCrossAlignment.center,
					children: post.files.map(_buildFile).toList()
				),
				const SizedBox(height: 12),
				text
			]
		);
	}
}