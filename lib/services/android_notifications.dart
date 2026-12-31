part of 'notifications.dart';

const _kVapid = 'BIWLEnki-wBHz1nqXomyJ82jlMRma-gJib52yxXXeGeOQDu5h5nPXR4DBaJTwKrJDrOPaKhFR7wC9YxHMQBFZHc';

class _FcmNotificationsToken implements _NotificationsToken {
	final String token;
	const _FcmNotificationsToken(this.token);

	@override
	Map<String, String> toMap() => {'type': 'fcm', 'token': token};
}

class _UnifiedPushNotificationsToken implements _NotificationsToken {
	final String endpoint;
	const _UnifiedPushNotificationsToken(this.endpoint);

	@override
	Map<String, String> toMap() => {
		'type': 'up',
		'endpoint': endpoint
	};
}

class AndroidNotifications {
	static const firebaseDistributor = 'fcm';
	static bool _isFcmAvailable = false;
	static final _androidRegistration = Mutex();
	static String? _fcmToken;
	static final List<Completer<String>> _unifiedPushNewEndpointCompleters = [];

	static Future<({String? current, List<String> providers})> getProviders() async {
		final current = await UnifiedPush.getDistributor();
		return (
			current: current ?? (_isFcmAvailable ? firebaseDistributor : null),
			providers: [
				if (_isFcmAvailable) firebaseDistributor,
				...await UnifiedPush.getDistributors()
			]
		);
	}

	static Future<void> _initialize({required bool unifiedPushBackground}) async {
		if (!unifiedPushBackground) {
			_isFcmAvailable = await _platform.invokeMethod<bool>('isFcmAvailable') ?? false;
			_platform.setMethodCallHandler((call) async {
				switch (call.method) {
					case 'fcmMessage':
						if (_fcmToken != null && Persistence.settings.usePushNotifications == true) {
							await Notifications._onMessage(call.arguments as Map);
						}
					case 'fcmNotificationOpened':
						Notifications._onMessageOpenedApp(call.arguments as Map);
					case 'fcmTokenChanged':
						final token = call.arguments as String;
						if (_fcmToken != null && _fcmToken != token && Persistence.settings.usePushNotifications == true) {
							_fcmToken = token;
							await Notifications._reinitializeChildren(allowDeleteAll: false);
						}
				}
			});
			final initial = await _platform.invokeMapMethod<String, String>('getInitialFcmNotification');
			if (initial != null) {
				Notifications._onMessageOpenedApp(initial);
			}
		}
		await FlutterLocalNotificationsPlugin().initialize(
			const InitializationSettings(
				android: AndroidInitializationSettings('@drawable/ic_stat_clover')
			),
			onDidReceiveNotificationResponse: _onLocalNotificationTapped,
			onDidReceiveBackgroundNotificationResponse: _onBackgroundLocalNotificationTapped
		);
		await FlutterLocalNotificationsPlugin().resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
		await UnifiedPush.initialize(
			onNewEndpoint: onNewUnifiedPushEndpoint,
			onUnregistered: onUnifiedPushUnregistered,
			onMessage: onUnifiedPushMessage
		);
		final initial = await FlutterLocalNotificationsPlugin().getNotificationAppLaunchDetails();
		if (initial?.didNotificationLaunchApp ?? false) {
			Notifications._onMessageOpenedApp(json.decode(initial!.notificationResponse!.payload!) as Map);
		}
		if (!unifiedPushBackground && Persistence.settings.usePushNotifications == true) {
			await _register();
		}
	}

	static Future<void> _enable() async {
		await _register();
		await FlutterLocalNotificationsPlugin().resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestNotificationsPermission();
	}

	static Future<void> _disable() async {
		await _androidRegistration.protect(() async {
			final hadFcm = _fcmToken != null;
			_fcmToken = null;
			await UnifiedPush.unregister();
			try {
				if (hadFcm) {
					await _platform.invokeMethod<void>('deleteFcmToken')
						.timeout(const Duration(seconds: 5));
				}
			}
			finally {
				await Notifications._reinitializeChildren(allowDeleteAll: true);
			}
		});
	}

	static Future<_NotificationsToken?> _getToken() async {
		final distributor = await UnifiedPush.getDistributor();
		if (distributor == null || distributor.isEmpty || distributor == 'com.moffatman.chan') {
			final token = _fcmToken;
			return token == null ? null : _FcmNotificationsToken(token);
		}
		final endpoint = Persistence.settings.lastUnifiedPushEndpoint;
		if (endpoint != null) {
			return _UnifiedPushNotificationsToken(endpoint);
		}
		return null;
	}

	@pragma('vm:entry-point')
	static Future<void> onNewUnifiedPushEndpoint(PushEndpoint endpoint, String instance) async {
		Persistence.settings.lastUnifiedPushEndpoint = endpoint.url;
		for (final completer in _unifiedPushNewEndpointCompleters) {
			completer.complete(endpoint.url);
		}
		_unifiedPushNewEndpointCompleters.clear();
		if (_fcmToken == null) {
			await Notifications._reinitializeChildren(allowDeleteAll: false);
		}
	}

	@pragma('vm:entry-point')
	static Future<void> onUnifiedPushUnregistered(String instance) async {
		if (_fcmToken != null) {
			return;
		}
		Persistence.settings.lastUnifiedPushEndpoint = null;
		Notifications._reinitializeChildren(allowDeleteAll: false);
	}

	static AndroidNotificationDetails _notificationDetails(Map<String, String> data) => AndroidNotificationDetails(
		'up', 'Unified Push',
		importance: Importance.high,
		priority: Priority.high,
		groupKey: _makeNotificationThreadId(data)
	);

	@pragma('vm:entry-point')
	static Future<void> onUnifiedPushMessage(PushMessage message, String instance) async {
		if (_fcmToken != null) {
			return;
		}
		final notification = json.decode(utf8.decode(message.content)) as Map;
		final data = (notification['data'] as Map).cast<String, String>();
		if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
			Notifications._onMessage(data);
		}
		else {
			FlutterLocalNotificationsPlugin().show(
				data['postId']?.tryParseInt ?? data['threadId']!.parseInt,
				notification['title'] as String?,
				notification['body'] as String?,
				NotificationDetails(android: _notificationDetails(data)),
				payload: json.encode(data)
			);
		}
	}

	@pragma('vm:entry-point')
	static Future<void> _onLocalNotificationTapped(NotificationResponse response) async {
		Notifications._onMessageOpenedApp(json.decode(response.payload!) as Map);
	}

	@pragma('vm:entry-point')
	static Future<void> _onBackgroundLocalNotificationTapped(NotificationResponse response) async {
		print('_onBackgroundLocalNotificationTapped(response: $response)');
	}

	static Future<String> _waitForNextUnifiedPushEndpoint() {
		final completer = Completer<String>();
		_unifiedPushNewEndpointCompleters.add(completer);
		return completer.future;
	}

	static Future<void> selectProvider(String distributor) => _androidRegistration.protect(() async {
		if (Persistence.settings.usePushNotifications != true) {
			return;
		}
		if (distributor == firebaseDistributor) {
			if (Persistence.settings.lastUnifiedPushEndpoint != null ||
					(await UnifiedPush.getDistributor())?.isNotEmpty == true) {
				await UnifiedPush.unregister();
				Persistence.settings.lastUnifiedPushEndpoint = null;
			}
			_fcmToken = null;
			try {
				final token = await _platform.invokeMethod<String>('getFcmToken')
					.timeout(const Duration(seconds: 5));
				if (token == null || token.isEmpty) {
					throw StateError('Firebase did not provide a messaging token');
				}
				await _platform.invokeMethod<void>('enableFcmDelegation');
				_fcmToken = token;
			}
			finally {
				await Notifications._reinitializeChildren(allowDeleteAll: false);
			}
			return;
		}
		final previousDistributor = await UnifiedPush.getDistributor();
		if (previousDistributor != distributor) {
			Persistence.settings.lastUnifiedPushEndpoint = null;
		}
		final future = _waitForNextUnifiedPushEndpoint();
		await UnifiedPush.saveDistributor(distributor);
		await UnifiedPush.register(vapid: _kVapid);
		final timeout = ExtendableTimeoutException.forKey(UnifiedPush, const Duration(seconds: 2));
		await future.timeout(timeout.duration, onTimeout: () async {
			if (previousDistributor != distributor) {
				await UnifiedPush.unregister();
			}
			throw timeout;
		});
		if (_fcmToken != null) {
			_fcmToken = null;
			await Notifications._reinitializeChildren(allowDeleteAll: false);
			await _platform.invokeMethod<void>('deleteFcmToken')
				.timeout(const Duration(seconds: 5));
		}
	});

	static Future<void> _register() async {
		final current = await UnifiedPush.getDistributor();
		if (current != null && current.isNotEmpty && current != 'com.moffatman.chan') {
			if (Persistence.settings.lastUnifiedPushEndpoint == null) {
				await selectProvider(current);
			}
			return;
		}
		// The removed embedded distributor is no longer discoverable. With no
		// external distributor selected, use native FCM on Google-enabled devices.
		if (_isFcmAvailable) {
			await selectProvider(firebaseDistributor);
			return;
		}
		final distributors = await UnifiedPush.getDistributors();
		for (final distributor in distributors) {
			try {
				await selectProvider(distributor);
				return;
			}
			on TimeoutException {
				print('UnifiedPush timed out waiting for $distributor endpoint');
			}
		}
	}
}
