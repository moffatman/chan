import 'package:chan/services/settings.dart';
import 'package:chan/services/util.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/injecting_navigator.dart';
import 'package:chan/widgets/util.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

class ScrollTracker {
	final ScrollTracker? _parent;
	final _children = <ScrollTracker>{};
	bool _isScrollingLocally = false;
	final _isScrolling = ValueNotifier(false);
	ValueListenable<bool> get isScrolling => _isScrolling;
	final _slowScrollDirection = ValueNotifier<VerticalDirection?>(null);
	ValueListenable<VerticalDirection?> get slowScrollDirection => _slowScrollDirection;

	VerticalDirection get lastNonNullDirection => slowScrollDirection.value ?? VerticalDirection.up;
	double _accumulatedScrollDelta = 0;
	bool _thisScrollHasDragDetails = false;
	double? _thisScrollEstimatedDestination;
	final _someNavigatorNavigated = EasyListenable();
	ChangeNotifier get someNavigatorNavigated => _someNavigatorNavigated;

	ScrollTracker({ScrollTracker? parent}) : _parent = parent {
		_parent?._attach(this);
	}

	void _attach(ScrollTracker child) {
		_children.add(child);
		_updateIsScrolling();
	}

	void _detach(ScrollTracker child) {
		_children.remove(child);
		_updateIsScrolling();
	}

	void reportDirection(VerticalDirection direction) {
		_slowScrollDirection.value = direction;
		_parent?.reportDirection(direction);
	}

	void setSubtreeDirection(VerticalDirection direction) {
		for (final child in _children) {
			child.setSubtreeDirection(direction);
		}
		_slowScrollDirection.value = direction;
	}

	void _setScrolling(bool scrolling) {
		_isScrollingLocally = scrolling;
		_updateIsScrolling();
	}

	void _updateIsScrolling() {
		final isScrolling = _isScrollingLocally || _children.any((child) => child.isScrolling.value);
		if (_isScrolling.value != isScrolling) {
			_isScrolling.value = isScrolling;
			_parent?._updateIsScrolling();
		}
	}

	bool _directionWouldChange(VerticalDirection direction) {
		return slowScrollDirection.value != direction ||
			(_parent?._directionWouldChange(direction) ?? false);
	}

	static bool _isMeaningfullyScrollable(ScrollMetrics metrics) {
		final displaySize = (PlatformDispatcher.instance.views.first.physicalSize / PlatformDispatcher.instance.views.first.devicePixelRatio) / Settings.instance.interfaceScale;
		return (metrics.extentTotal - 350) > displaySize.height;
	}

	void _onNotification(ViewportNotificationMixin notification) {
		if (notification is ScrollNotification) {
			if (notification.metrics.axis != Axis.vertical) {
				return;
			}
			if (notification.context case final context?) {
				final primaryController = PrimaryScrollController.maybeOf(context);
				final primaryMetrics = primaryController?.tryPosition;
				if (primaryMetrics?.viewportDimension != notification.metrics.viewportDimension
						|| primaryMetrics?.pixels != notification.metrics.pixels) {
					// Not a real scroll of primary scrollable
					return;
				}
				if (!TickerMode.valuesOf(context).enabled) {
					// Background tab or something
					return;
				}
				// ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
				if (primaryController?.tryPosition?.activity case BallisticScrollActivity activity) {
					_thisScrollEstimatedDestination = activity.simulation.x(double.infinity);
				}
			}
			final isMeaningfullyScrollable = _isMeaningfullyScrollable(notification.metrics);
			if (notification is ScrollStartNotification) {
				_setScrolling(true);
				_thisScrollHasDragDetails = false;
				_thisScrollEstimatedDestination = null;
			}
			else if (notification is ScrollEndNotification) {
				_setScrolling(false);
				if (notification.metrics.extentBefore < 5) {
					// At the top of the scroll view. We may not be showing due to automated scroll.
					// But it's still appropriate to show stuff now.
					reportDirection(VerticalDirection.up);
				}
			}
			else if (notification is ScrollUpdateNotification) {
				_thisScrollHasDragDetails |= notification.dragDetails != null;
				if (_thisScrollHasDragDetails && isMeaningfullyScrollable) {
					final delta = notification.scrollDelta ?? 0;
					final isPastTop = notification.metrics.pixels > notification.metrics.minScrollExtent;
					final isOverscrollBottom = notification.metrics.pixels > notification.metrics.maxScrollExtent;
					final willReachEnd = switch (_thisScrollEstimatedDestination) {
						double pixels => pixels >= notification.metrics.maxScrollExtent,
						null => false
					};
					if (!isOverscrollBottom) {
						if ((isPastTop || delta < 0) &&
								(notification.metrics.pixels < notification.metrics.maxScrollExtent || delta > 0)) {
							_accumulatedScrollDelta += delta;
						}
						_accumulatedScrollDelta = _accumulatedScrollDelta.clamp(-51, 51);
						if (_accumulatedScrollDelta > 50 && _directionWouldChange(VerticalDirection.down) && !willReachEnd) {
							_accumulatedScrollDelta = 0;
							reportDirection(VerticalDirection.down);
						}
						else if (_accumulatedScrollDelta < -50 && _directionWouldChange(VerticalDirection.up)) {
							_accumulatedScrollDelta = 0;
							reportDirection(VerticalDirection.up);
						}
					}
					else if (delta > 0 && _directionWouldChange(VerticalDirection.up)) {
						// Reveal only once scrolling past the bottom. The forked viewport
						// preserves the bottom-relative offset as the bars resize it.
						// Keep some hysteresis before another downward scroll hides them.
						_accumulatedScrollDelta = -31;
						reportDirection(VerticalDirection.up);
					}
				}
			}
		}
		else if (notification is ScrollMetricsNotification) {
			final primaryMetrics = PrimaryScrollController.maybeOf(notification.context)?.tryPosition;
			if (primaryMetrics?.viewportDimension != notification.metrics.viewportDimension
					|| primaryMetrics?.pixels != notification.metrics.pixels) {
				// Not a real scroll of primary scrollable
				return;
			}
			if (!TickerMode.valuesOf(notification.context).enabled) {
				// Background tab or something
				return;
			}
			final isMeaningfullyScrollable = _isMeaningfullyScrollable(notification.metrics);
			if (!isMeaningfullyScrollable) {
				// Scrollable size has shrunk, show the bars
				reportDirection(VerticalDirection.up);
			}
		}
	}

	void navigatorDidChange({required bool weak}) {
		if (!weak) {
			_notifyNavigation();
			reportDirection(VerticalDirection.up);
		}
		_setScrolling(false);
	}

	void _notifyNavigation() {
		_someNavigatorNavigated.didUpdate();
		_parent?._notifyNavigation();
	}

	void reset() {
		_setScrolling(false);
		_thisScrollHasDragDetails = false;
		_accumulatedScrollDelta = 0;
		_slowScrollDirection.value = VerticalDirection.up;
	}

	void dispose() {
		_parent?._detach(this);
		_isScrolling.dispose();
		_slowScrollDirection.dispose();
		_someNavigatorNavigated.dispose();
	}
}

class ScrollTrackerScope extends StatelessWidget {
	final ScrollTracker tracker;
	final Widget child;

	const ScrollTrackerScope({required this.tracker, required this.child, super.key});

	@override
	Widget build(BuildContext context) {
		return Provider<ScrollTracker>.value(
			value: tracker,
			child: NotificationListener<ViewportNotificationMixin>(
				onNotification: (notification) {
					final source = switch (notification) {
						ScrollNotification(:final context) => context,
						ScrollMetricsNotification(:final context) => context,
						_ => null
					};
					// Only the innermost scope handles the notification. Its tracker
					// forwards the resulting state to the app-wide tracker.
					if (source?.read<ScrollTracker?>() == tracker) {
						tracker._onNotification(notification);
					}
					return false;
				},
				child: child
			)
		);
	}
}

class AncestorScrollBuilder extends StatefulWidget {
	final Widget Function(BuildContext context, VerticalDirection direction, Widget? child) builder;
	final Widget? child;

	const AncestorScrollBuilder({
		required this.builder,
		this.child,
		super.key
	});

	@override
	createState() => _AncestorScrollBuilderState();
}

class _AncestorScrollBuilderState extends State<AncestorScrollBuilder> {
	ScrollTracker? _tracker;
	VerticalDirection direction = VerticalDirection.up;

	void _onSlowScrollDirectionChange() async {
		final lastDirection = direction;
		direction = _tracker!.lastNonNullDirection;
		if (direction == lastDirection) {
			return;
		}
		await SchedulerBinding.instance.endOfFrame;
		if (mounted) {
			setState(() {});
		}
	}

	@override
	Widget build(BuildContext context) {
		final tracker = context.watch<ScrollTracker?>();
		if (_tracker != tracker) {
			_tracker?.slowScrollDirection.removeListener(_onSlowScrollDirectionChange);
			_tracker = tracker;
			direction = tracker?.lastNonNullDirection ?? VerticalDirection.up;
			tracker?.slowScrollDirection.addListener(_onSlowScrollDirectionChange);
		}
		return widget.builder(context, direction, widget.child);
	}

	@override
	void dispose() {
		super.dispose();
		_tracker?.slowScrollDirection.removeListener(_onSlowScrollDirectionChange);
	}
}

class ScrollTrackerNavigatorObserver extends NavigatorObserver {
	static bool _hapticsSuppressed = false;

	static void withoutHaptics(VoidCallback navigate) {
		final wasSuppressed = _hapticsSuppressed;
		_hapticsSuppressed = true;
		try {
			navigate();
		} finally {
			_hapticsSuppressed = wasSuppressed;
		}
	}

	static bool _isWeakIsh(Route route) {
		return route is TransparentRoute || route is PopupRoute;
	}
	
	@override
	void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
		// Initial routes are also pushed when a navigator is created.
		if (!_hapticsSuppressed && previousRoute != null && route.settings.name != PrimaryScrollControllerInjectingNavigatorState.kInitialAboveRoot && route is! HapticRouteMixin) {
			lightHapticFeedback();
		}
		navigator!.context.read<ScrollTracker?>()?.navigatorDidChange(weak: _isWeakIsh(route));
	}

	@override
	void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
		if (!_hapticsSuppressed) lightHapticFeedback();
		navigator!.context.read<ScrollTracker?>()?.navigatorDidChange(weak: _isWeakIsh(route));
	}
}
