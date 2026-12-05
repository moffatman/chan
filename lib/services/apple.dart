import 'dart:async';
import 'dart:io';

import 'package:chan/main.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:mutex/mutex.dart';

const _platform = MethodChannel('com.moffatman.chan/apple');

bool isOnMac = false;
bool isDevelopmentBuild = false;

Future<void> initializeIsOnMac() async {
	if (!Platform.isIOS) {
		return;
	}
  try {
		isOnMac = await _platform.invokeMethod<bool>('isOnMac') ?? false;
	}
	on MissingPluginException {
		return;
	}
	catch (e, st) {
		print(e);
		print(st);
	}
}

Future<void> initializeIsDevelopmentBuild() async {
	if (!Platform.isIOS) {
		return;
	}
	try {
		isDevelopmentBuild = await _platform.invokeMethod<bool>('isDevelopmentBuild') ?? false;
	}
	on MissingPluginException {
		return;
	}
	catch (e, st) {
		print(e);
		print(st);
	}
}

Future<void> initializeAppleChannel() async {
	if (!Platform.isIOS) {
		return;
	}
	_platform.setMethodCallHandler((call) async {
		if (call case MethodCall(
			method: 'receivedHandoffUrl',
			arguments: {'url': String url}
		)) {
			fakeLinkStream.add(url);
		}
		else if (call case MethodCall(method: 'duoLayoutChanged', arguments: Map arguments)) {
			final side = switch (arguments['side']) {
				1 => AxisDirection.left,
				2 => AxisDirection.right,
				3 => AxisDirection.up,
				_ => null
			};
			double inset(String key) => (arguments[key] as num?)?.toDouble() ?? 0;
			duoLayout.value = side == null ? null : (
				side: side,
				padding: arguments.containsKey('top')
					? EdgeInsets.fromLTRB(inset('left'), inset('top'), inset('right'), inset('bottom'))
					: null
			);
		}
	});
}

Timer? _nullUrlTimer;

Future<void> setHandoffUrl(String? url) async {
	if (!Platform.isIOS) {
		return;
	}
	try {
		if (url != null) {
			_nullUrlTimer?.cancel();
			_nullUrlTimer = null;
			await _platform.invokeMethod('setHandoffUrl', {
				'url': url
			});
		}
		else {
			_nullUrlTimer ??= Timer(const Duration(seconds: 1), () {
				_platform.invokeMethod('setHandoffUrl');
				_nullUrlTimer = null;
			});
		}
	}
	on MissingPluginException {
		return;
	}
	catch (e, st) {
		print(e);
		print(st);
	}
}

final _additionalSafeAreaInsetsLock = Mutex();
final _additionalSafeAreaInsetsMap = <String, EdgeInsets>{};
EdgeInsets sumAdditionalSafeAreaInsets() => _additionalSafeAreaInsetsMap.values.fold(EdgeInsets.zero, (sum, a) => sum + a);
Future<void> setAdditionalSafeAreaInsets(String key, EdgeInsets insetsForKey) => _additionalSafeAreaInsetsLock.protect(() async {
	if (!Platform.isIOS) {
		return;
	}
	if (_additionalSafeAreaInsetsMap[key] == insetsForKey) {
		return;
	}
	_additionalSafeAreaInsetsMap[key] = insetsForKey;
	final insets = sumAdditionalSafeAreaInsets();
	await _platform.invokeMethod('setAdditionalSafeAreaInsets', {
		'top': insets.top,
		'left': insets.left,
		'right': insets.right,
		'bottom': insets.bottom
	});
});

Future<void> resetAdditionalSafeAreaInsets() => _additionalSafeAreaInsetsLock.protect(() async {
	if (!Platform.isIOS) {
		return;
	}
	_additionalSafeAreaInsetsMap.clear();
	await _platform.invokeMethod('setAdditionalSafeAreaInsets', {
		'top': 0.0,
		'left': 0.0,
		'right': 0.0,
		'bottom': 0.0
	});
});

Future<List<String>> getUIFontFamilyNames() async {
	final result = await _platform.invokeListMethod<String>('getUIFontFamilyNames');
	if (result == null) {
		throw Exception('Error listing local fonts');
	}
	return result;
}

/// The system bar's edge and any clearance provided by the native bar layout.
typedef DuoLayout = ({AxisDirection side, EdgeInsets? padding});

extension DuoLayoutProperties on DuoLayout {
	bool get hasSidebar => side == AxisDirection.left || side == AxisDirection.right;
}

final duoLayout = ValueNotifier<DuoLayout?>(null);

Future<void> configureDuoLayout({double barWidth = 85}) async {
	if (!Platform.isIOS) return;
	try {
		await _platform.invokeMethod<void>('configureDuoLayout', {
			'barWidth': barWidth,
			'navigationBarHeight': 44 * barWidth / 85
		});
	}
	on MissingPluginException {
		return;
	}
}
