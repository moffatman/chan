import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:io';

import 'package:chan/services/dark_mode_browser.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/interceptor.dart';
import 'package:chan/services/persistence.dart';
import 'package:chan/services/report_bug.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/tls.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/util.dart';
import 'package:chan/widgets/adaptive.dart';
import 'package:chan/widgets/util.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:html/parser.dart';
import 'package:html/dom.dart' as dom;
import 'package:mutex/mutex.dart';

const kCloudflare = 'cloudflare';
const kRetryIfCloudflare = 'retry_cloudflare';
const kRedirectGateway = 'redirect_gateway';
const kTrustUnknownCerts = 'trust_unknown_certs';

extension CloudflareWanted on RequestOptions {
	bool get cloudflare => extra[kCloudflare] == true;
	bool get retryIfCloudflare => extra[kRetryIfCloudflare] == true;
	RequestPriority get priority => (extra[kPriority] as RequestPriority?) ?? RequestPriority.functional;
}
extension CloudflareHandled on Response {
	bool get cloudflare => extra[kCloudflare] == true;
}
extension HtmlTitle on Response {
	String? get htmlTitle {
		if ((headers.value(Headers.contentTypeHeader)?.contains('text/html') ?? false) &&
				(data is String || data is List<int>)) {
			return parse(data).querySelector('title')?.text;
		}
		return null;
	}
	String? get html {
		if (headers.value(Headers.contentTypeHeader)?.contains('text/html') ?? false) {
			if (data case String string) {
				return string;
			}
			if (data case List<int> bytes) {
				return utf8.decode(bytes);
			}
		}
		return null;
	}
}

Future<String> _bodyAsString(dynamic data) async => switch (data) {
	String raw => raw,
	List<int> bytes => utf8.decode(bytes),
	ResponseBody stream => await utf8.decodeStream(stream.stream),
	Object? other => jsonEncode(other)
};

Future<({Uint8List data, String contentType})?> _requestDataAsBytes(RequestOptions options) async {
	if (options.method.toUpperCase() == 'GET') {
		// GET cannot include body. WebView will break if you include it
		return null;
	}
	if (options.data == null) {
		return null;
	}
	final Uint8List data;
	final String contentType;
	if (options.data case FormData fd) {
		contentType = 'multipart/form-data; boundary=${fd.boundary}';
		data = Uint8List.fromList(await fd.finalize().fold<List<int>>([], (a, b) => a + b));
	}
	else if (options.data case String str) {
		data = utf8.encode(str);
		contentType = 'text/plain';
	}
	else if (Transformer.isJsonMimeType(options.contentType)) {
		data = utf8.encode(jsonEncode(options.data));
		contentType = 'application/json';
	}
	else if (options.data case Map map) {
		contentType = Headers.formUrlEncodedContentType;
		data = utf8.encode(Transformer.urlEncodeMap(map));
	}
	else {
		return null;
	}
	return (data: data, contentType: contentType);
}

extension _Cloudflare on RequestPriority {
	bool get shouldPopupCloudflare => switch(this) {
		RequestPriority.interactive || RequestPriority.functional => true,
		RequestPriority.cosmetic || RequestPriority.lowest => false
	};
}

extension _RetryBecauseCloudflare on Response {
	bool get retryBecauseCloudflare => cloudflare && (requestOptions.retryIfCloudflare || (requestOptions.followRedirects && statusCode == 302));
		
}

final _initialAllowNonInteractiveWebvieWhen = (timePasses: DateTime(2000), hostPasses: '');
var _allowNonInteractiveWebviewWhen = _initialAllowNonInteractiveWebvieWhen;
void _resetAllowNonInteractiveWebview(BuildContext context) {
	_allowNonInteractiveWebviewWhen = _initialAllowNonInteractiveWebvieWhen;
}

class CloudflareHandlerRateLimitException extends ExtendedException {
	final String message;
	const CloudflareHandlerRateLimitException(this.message);
	@override
	bool get isReportable => false;
	@override
	Map<String, FutureOr<void> Function(BuildContext)> get remedies => const {
		'Reset timer': _resetAllowNonInteractiveWebview
	};
	@override
	String toString() => message;
}

class CloudflareHandlerNotAllowedException implements Exception {
	const CloudflareHandlerNotAllowedException();
	@override
	String toString() => 'Cloudflare handling disabled for this request';
}

class CloudflareHandlerInterruptedException extends ExtendedException {
	final String gatewayName;
	const CloudflareHandlerInterruptedException(this.gatewayName);
	@override
	bool get isReportable => false;
	@override
	String toString() => '$gatewayName challenge handler interrupted';
}

class CloudflareHandlerBlockedException implements Exception {
	const CloudflareHandlerBlockedException();
	@override
	String toString() => 'Cloudflare clearance was blocked by the server';
}

class CloudflareWebResourceRequestFailed implements Exception {
	final WebResourceRequest request;
	final WebResourceError error;
	CloudflareWebResourceRequestFailed(this.request, this.error);
	@override
	String toString() => 'Cloudflare handler request failed\nRequest:$request\nError:$error';
}

({dynamic data, bool isJson}) _decode(ResponseType type, String data) {
	if (type == ResponseType.json && (data.startsWith('{') || data.startsWith('['))) {
		try {
			return (data: jsonDecode(data), isJson: true);
		}
		on FormatException {
			// ignore
		}
	}
	if (type == ResponseType.bytes) {
		return (data: utf8.encode(data), isJson: false);
	}
	if (type == ResponseType.stream) {
		return (data: ResponseBody.fromString(data, 200), isJson: false);
	}
	return (data: data, isJson: false);
}


typedef _CloudflareResponse = ({String? content, Uri? uri, int? statusCode});

extension on _CloudflareResponse {
	Response? response(RequestOptions options) {
		final resp = switch (content) {
			null => (data: null, isJson: false),
			String content => _decode(options.responseType ?? ResponseType.json, content)
		};
		return Response(
			requestOptions: options,
			data: resp.data,
			isRedirect: uri != options.uri,
			redirects: [
				if (uri != null && uri != options.uri) RedirectRecord(302, 'GET', uri!)
			],
			headers: Headers.fromMap({
				if (resp.isJson) Headers.contentTypeHeader: [Headers.jsonContentType],
				if (uri != null && uri != options.uri) 'location': [
					if (uri?.host == options.uri.host)
						// Relative path
						uri!.path
					else
						uri.toString()
				]
			}),
			statusCode: content == null ? 302 : (statusCode ?? 200),
			extra: {
				kCloudflare: true
			}
		);
	}
}

extension _TopLevelHost on Uri {
	String get topLevelHost {
		final host = this.host;
		final lastDotPos = host.lastIndexOf('.');
		if (lastDotPos <= 0) {
			// Something weird just give up
			return host;
		}
		final secondLastDotPos = host.lastIndexOf('.', lastDotPos - 1);
		if (secondLastDotPos == -1) {
			// No subdomain
			return host;
		}
		return host.substring(secondLastDotPos + 1);
	}
}

extension _WebViewRedirect on Uri {
	bool get looksLikeWebViewRedirect => host.isEmpty && scheme != 'data';
}

extension _FillInBlanks on Uri {
	Uri fillInFrom(Uri otherUri) => replace(
		scheme: scheme.nonEmptyOrNull ?? otherUri.scheme,
		host: host.nonEmptyOrNull ?? otherUri.host
	);
}

class CloudflareUserException extends ExtendedException {
	final Uri originalUrl;
	CloudflareUserException({
		required this.originalUrl,
		required Uri? currentUrl,
		required List<io.Cookie> cookies,
		required String? html,
		required String? title
	}) : super(
		additionalFiles: {
			'log.txt': utf8.encode('Original URL: $originalUrl\nCurrent URL: $currentUrl\nCookies: $cookies\nTitle: $title\nHTML follows:\n$html')
		}
	);
	@override
	bool get isReportable => true;
	@override
	String toString() => 'CloudflareUserException(originalUrl: $originalUrl)';
}

/// Block any processing while Cloudflare is clearing, so that the new cookies
/// can be injected by a later interceptor
class CloudflareBlockingInterceptor extends InterceptorBase {
	@override
	Future<void> onRequestImpl(RequestOptions options, RequestInterceptorHandler handler) => runEphemerallyLocked(options.uri.topLevelHost, (wasLocked) async {
		handler.next(options);
	}, cancelToken: options.cancelToken);
}

class CloudflareInterceptor extends InterceptorBase {
	final ImageboardSiteArchive? site;
	CloudflareInterceptor(this.site);

	static bool _titleMatches(String title) {
		return [
			'Cloudflare',
			'Just a moment',
			'Please wait',
			'Verification Required',
			'Un momento',
			'Um momento'
			'لحظة',
			'Managed challenge'
		].any((snippet) => title.contains(snippet)) || [
			'…',
			'...'
		].any((ending) => title.endsWith(ending));
	}

	Future<bool> _responseMatches(Response response) async {
		if ([203, 403, 503].contains(response.statusCode) && (response.headers.value(Headers.contentTypeHeader)?.contains('text/html') ?? false)) {
			if (response.headers.value('cf-mitigated') == 'challenge') {
				// Hopefully this catches the streamed ones
				return true;
			}
			if (response.data is ResponseBody) {
				// Can't really inspect it
				return false;
			}
			final document = parse(response.data);
			final title = document.querySelector('title')?.text ?? '';
			return _titleMatches(title);
		}
		if (await site?.getRedirectGateway(response.realUri, () => response.htmlTitle, () async => response.html) != null) {
			return true;
		}
		return false;
	}

	static bool _bodyMatchesBlock(String data) {
		final lower = data.toLowerCase();
		return [
			'you have been blocked',
			'the action you just performed triggered the security solution',
			'https://www.cloudflare.com/5xx-error-landing'
		].every((substring) => lower.contains(substring));
	}

	static Future<bool> _responseMatchesBlock(Response response) async {
		if ([403, 503].contains(response.statusCode) && (response.headers.value(Headers.contentTypeHeader)?.contains('text/html') ?? false)) {
			if (response.data is ResponseBody) {
				// Can't really inspect it
				return false;
			}
			return _bodyMatchesBlock(await _bodyAsString(response.data));
		}
		return false;
	}

	static Future<_CloudflareResponse> Function(InAppWebViewController, Uri?, bool, int?) _buildHandler(Uri initialUrl) => (controller, uri, isCancelledMedia, statusCode) async {
		if (uri?.looksLikeWebViewRedirect ?? false) {
			final correctedUri = uri!.replace(
				scheme: initialUrl.scheme,
				host: initialUrl.host
			);
			return (content: null, uri: correctedUri, statusCode: statusCode);
		}
		if (isCancelledMedia) {
			return (content: null, uri: uri, statusCode: statusCode);
		}
		final html = await controller.getHtml() ?? '';
		final document = parse(html);
		final headNodes = document.head?.nodes.toList() ?? [];
		headNodes.removeWhere((node) {
			if (node is dom.Element && node.localName == 'style' && node.innerHtml == kDarkModeCss) {
				// We injected it
				return true;
			}
			if (node is dom.Element && node.localName == 'meta' && node.attributes['name'] == 'color-scheme') {
				// This one shows up sometimes on iOS
				return true;
			}
			if (node is dom.Element && node.localName == 'meta' && node.attributes['charset'] == 'utf-8') {
				// This one shows up on Android
				return true;
			}
			return false;
		});
		if (headNodes.isEmpty) {
			// This is a dummy page
			if (document.body?.nodes.tryFirst case dom.Element e) {
				if (e.localName == 'pre') {
					return (content: e.text, uri: uri, statusCode: statusCode);
				}
			}
			if (document.body?.innerHtml case String content) {
				return (content: content, uri: uri, statusCode: statusCode);
			}
		}
		return (content: html, uri: uri, statusCode: statusCode);
	};

	static const _kDefaultGatewayName = 'Cloudflare';
	static const kDefaultHeadlessTime = Duration(seconds: 5);
	static const _kUserInputChannelName = 'userInput';

	static final _webViewLock = Mutex();
	static Future<T> _useWebview<T extends Object>({
		required Future<T?> Function(InAppWebViewController, Uri?, bool isCancelledMedia, int? statusCode) handler,
		bool skipHeadless = false,
		bool trustUnknownCerts = false,
		Duration headlessTime = kDefaultHeadlessTime,
		InAppWebViewInitialData? initialData,
		URLRequest? initialUrlRequest,
		required String userAgent,
		required Uri cookieUrl,
		required RequestPriority priority,
		String gatewayName = _kDefaultGatewayName,
		required ImageboardSiteArchive? site,
		required StackTrace sourceStackTrace,
		CancelToken? cancelToken
	}) => _webViewLock.protect(() async {
		if (cancelToken?.isCancelled ?? false) {
			// May have been cancelled during a lock
			throw CloudflareHandlerInterruptedException(gatewayName);
		}
		assert(initialData != null || initialUrlRequest != null);
		HeadlessInAppWebView? headlessWebView;
		try {
			final headlessTimePseudoCookieKey = 'headlessTime_${cookieUrl.host}_$gatewayName';
			Duration? knownHeadlessTime;
			if ((await Persistence.currentCookies.readPseudoCookie(headlessTimePseudoCookieKey))?.tryParseDouble case final seconds?) {
				knownHeadlessTime = DurationConversion.max(headlessTime, DurationConversion.fromSeconds(seconds));
				if (knownHeadlessTime > const Duration(seconds: 14)) {
					// Unreasonable
					knownHeadlessTime = null;
				}
			}
			final manager = CookieManager.instance();
			await manager.deleteAllCookies();
			final cookies = await Persistence.currentCookies.loadForRequest(cookieUrl);
			for (final cookie in cookies) {
				if (cookie.value.isEmpty) {
					continue;
				}
				await manager.setCookie(
					url: WebUri.uri(cookieUrl),
					domain: cookie.domain,
					name: cookie.name,
					value: cookie.value,
					path: cookie.path ?? '/',
					expiresDate: cookie.expires?.millisecondsSinceEpoch,
					maxAge: cookie.maxAge,
					isHttpOnly: cookie.httpOnly,
					isSecure: cookie.secure,
					sameSite: HTTPCookieSameSitePolicy.fromValue(cookie.sameSite?.name)
				);
			}
			final initialSettings = InAppWebViewSettings(
				userAgent: userAgent,
				clearCache: true,
				clearSessionCache: true,
				mediaPlaybackRequiresUserGesture: true,
				mediaType: 'text/html',
				transparentBackground: true
			);
			final firstLoad = Completer<void>();
			(Uri, int)? lastNavigationResponse;
			InAppWebViewController? lastController;
			late ValueChanged<AsyncSnapshot<T>> callback_;
			AsyncSnapshot<T>? callbackValue;
			final lastResource = Completer<void>();
			Timer? lastResourceTimer;
			bool requiredUserInput = false;
			final startTime = DateTime.now();
			void resetResourceTimer() {
				if (!lastResource.isCompleted) {
					lastResourceTimer?.cancel();
					lastResourceTimer = Timer(const Duration(milliseconds: 1500), lastResource.complete);
				}
			}
			void callback(AsyncSnapshot<T> value) {
				if (callbackValue != null) {
					print('Tried to callback with $value');
					print('Already had $callbackValue');
					Future.error(Exception('Tried to callback with $value, but already had $callbackValue'), StackTrace.current);
					return;
				}
				callbackValue = value;
				if (!requiredUserInput) {
					final thisDuration = DateTime.now().difference(startTime) + const Duration(seconds: 1);
					if (thisDuration > (knownHeadlessTime ?? headlessTime)) {
						Persistence.currentCookies.writePseudoCookie(headlessTimePseudoCookieKey, thisDuration.inSecondsFloat.toString());
					}
				}
				else if (knownHeadlessTime != null) {
					// Reset back to default
					Persistence.currentCookies.deletePseudoCookie(headlessTimePseudoCookieKey);
				}
				callback_(value);
			}
			void onWebViewCreated(InAppWebViewController controller) {
				controller.addJavaScriptHandler(handlerName: _kUserInputChannelName, callback: (event) {
					requiredUserInput = true;
				});
			}
			void onReceivedError(InAppWebViewController controller, WebResourceRequest request, WebResourceError error) async {
				if (callbackValue == null && !firstLoad.isCompleted && (request.isForMainFrame ?? false)) {
					await Future.delayed(const Duration(seconds: 3));
					// Maybe it recovered...?
					if (callbackValue == null && !firstLoad.isCompleted) {
						callback(AsyncSnapshot.withError(ConnectionState.done, CloudflareWebResourceRequestFailed(request, error), StackTrace.current));
					}
				}
			}
			Future<NavigationResponseAction?> onNavigationResponse(InAppWebViewController controller, NavigationResponse response) async {
				resetResourceTimer();
				if ((response.response?.url, response.response?.statusCode) case (Uri, int) resp when response.isForMainFrame) {
					lastNavigationResponse = resp;
				}
				final mime = (response.response?.mimeType ?? '');
				if (mime.startsWith('video/') || mime.startsWith('image/')) {
					() async {
						await Persistence.saveCookiesFromWebView(response.response?.url ?? cookieUrl);
						final result = await handler(controller, response.response?.url, true, response.response?.statusCode);
						if (result != null) {
							callback(AsyncSnapshot.withData(ConnectionState.done, result));
						}
					}();
					return NavigationResponseAction.CANCEL;
				}
				return NavigationResponseAction.ALLOW;
			}
			WebUri? lastLoadedUrl;
			void onLoadStop(InAppWebViewController controller, WebUri? uri) async {
				resetResourceTimer();
				lastController = controller;
				await maybeApplyDarkModeBrowserJS(controller);
				final isFirstLoad = !firstLoad.isCompleted;
				if (isFirstLoad) {
					firstLoad.complete();
				}
				if (cancelToken?.isCancelled ?? false) {
					return;
				}
				final title = await controller.getTitle() ?? '';
				// Android WebView in-band error page check
				if (Platform.isAndroid && (
					title == 'Web page not available' ||
					title == 'Webpage not available' ||
					cookieUrl.toString().contains(title))
				) {
					final html = await controller.getHtml() ?? '';
					if (html.contains('<!-- Upside down Android -->') && html.contains('<!-- Error description or suggestions -->')) {
						final error = (parse(html).body?.text ?? title).trim();
						callback(AsyncSnapshot.withError(ConnectionState.done, Exception(error), StackTrace.current));
						return;
					}
				}
				final currentGateway = switch (uri) {
					Uri uri => await site?.getRedirectGateway(uri, () => title, () => controller.getHtml()),
					_ => null
				};
				if (uri != null && currentGateway == null && (!_titleMatches(title) || uri.looksLikeWebViewRedirect)) {
					try {
						await Persistence.saveCookiesFromWebView(uri);
						final value = await handler(controller, uri, false, lastNavigationResponse?.$1 == uri ? lastNavigationResponse?.$2 : null);
						if (value != null) {
							callback(AsyncSnapshot.withData(ConnectionState.done, value));
							return;
						}
					}
					catch (e, st) {
						callback(AsyncSnapshot.withError(ConnectionState.done, e, st));
						return;
					}
				}
				final html = await controller.getHtml() ?? '';
				if (_bodyMatchesBlock(html)) {
					callback(AsyncSnapshot.withError(ConnectionState.done, const CloudflareHandlerBlockedException(), StackTrace.current));
					return;
				}
				if (currentGateway?.autoClickSelector case final autoClickSelector? when uri != lastLoadedUrl) {
					await controller.evaluateJavascript(source: 'document.querySelector("$autoClickSelector").click()');
				}
				await controller.evaluateJavascript(source: 'document.addEventListener("click", function(evt) {window.flutter_inappwebview.callHandler("$_kUserInputChannelName", "click")}, false)');
				await controller.evaluateJavascript(source: 'window.addEventListener("blur", function(evt) {window.flutter_inappwebview.callHandler("$_kUserInputChannelName", "blur")}, false)');
				await controller.evaluateJavascript(source: 'window.focus()');
				lastLoadedUrl = uri;
			}
			void onLoadResource(InAppWebViewController controller, LoadedResource resource) {
				resetResourceTimer();
			}
			Future<ServerTrustAuthResponse?> Function(InAppWebViewController, URLAuthenticationChallenge)? onReceivedServerTrustAuthRequest;
			if (trustUnknownCerts) {
				onReceivedServerTrustAuthRequest = (controller, challenge) async {
					// This only works on Android
					return ServerTrustAuthResponse(
							action: ServerTrustAuthResponseAction.PROCEED);
				};
			}
			final headlessCompleter = Completer<AsyncSnapshot<T>>();
			callback_ = headlessCompleter.complete;
			headlessWebView = HeadlessInAppWebView(
				initialSettings: initialSettings,
				initialUrlRequest: initialUrlRequest,
				initialData: initialData,
				onWebViewCreated: onWebViewCreated,
				onLoadStop: onLoadStop,
				onNavigationResponse: onNavigationResponse,
				onLoadResource: onLoadResource,
				onReceivedError: onReceivedError,
				onReceivedServerTrustAuthRequest: onReceivedServerTrustAuthRequest,
				onConsoleMessage: kDebugMode ? (controller, msg) => print(msg) : null
			);
			await headlessWebView.run();
			if (!skipHeadless && priority.shouldPopupCloudflare) {
				// Show toast after firstLoad, with a bit of time to clear in case we never get challenged
				() async {
					if (knownHeadlessTime case final time?) {
						await Future.delayed(time - const Duration(seconds: 1));
					}
					else {
						await firstLoad.future;
						await Future.delayed(const Duration(milliseconds: 500));
					}
					if (!headlessCompleter.isCompleted) {
						showToast(
							context: ImageboardRegistry.instance.context!,
							message: 'Authorizing $gatewayName\n${cookieUrl.host}',
							icon: CupertinoIcons.cloud
						);
					}
				}();
			}
			await Future.any([
				headlessCompleter.future,
				Future.delayed(knownHeadlessTime ?? headlessTime),
				if (skipHeadless) firstLoad.future.then((_) => Future.delayed(const Duration(milliseconds: 150)))
				// On Cloudflare, show the page after first load has all resources settle down
				// If non-interactive check worked before, try not to pop up
				else if (gatewayName == _kDefaultGatewayName && knownHeadlessTime == null) lastResource.future,
				if (cancelToken?.whenCancel case Future<DioError> whenCancel) whenCancel
			]);
			if (headlessCompleter.isCompleted) {
				final snapshot = await headlessCompleter.future;
				if (snapshot.data case T data) {
					return data;
				}
				else {
					throw Error.throwWithStackTrace(snapshot.error!, snapshot.stackTrace ?? StackTrace.current);
				}
			}
			switch (priority) {
				case RequestPriority.lowest:
				case RequestPriority.cosmetic:
					// We gave it a shot with headless...
					throw const CloudflareHandlerNotAllowedException();
				case RequestPriority.functional:
					if (DateTime.now().isBefore(_allowNonInteractiveWebviewWhen.timePasses)) {
						// User recently rejected a non-interactive cloudflare login, reject it
						throw CloudflareHandlerRateLimitException('Too many Cloudflare challenges! Try again ${formatRelativeTime(_allowNonInteractiveWebviewWhen.timePasses)}');
					}
				case RequestPriority.interactive:
					// Allow popup
			}
			if (cancelToken?.isCancelled ?? false) {
				Persistence.currentCookies.deletePseudoCookie(headlessTimePseudoCookieKey);
				throw CloudflareHandlerInterruptedException(gatewayName);
			}
			final navigator = Navigator.of(ImageboardRegistry.instance.context!);
			final settings = RouteSettings(name: 'cloudflare${DateTime.now().millisecondsSinceEpoch}');
			cancelToken?.whenCancel.then((_) {
				// Close the popup if still open
				navigator.popUntil((r) => r.settings != settings);
			});
			callback_ = (snapshot) {
				// The user might have popped it already
				bool okToPop = false;
				navigator.popUntil((r) {
					okToPop = r.settings == settings;
					return true;
				});
				if (okToPop) {
					navigator.pop(snapshot);
				}
			};
			final ret = await navigator.push<AsyncSnapshot<T>>(adaptivePageRoute(
				builder: (context) => AdaptiveScaffold(
					bar: AdaptiveBar(
						title: Text('$gatewayName Login'),
						actions: [
							AdaptiveIconButton(
								icon: const Icon(CupertinoIcons.exclamationmark_triangle),
								onPressed: () async {
									reportBug(CloudflareUserException(
										originalUrl: cookieUrl,
										currentUrl: (await lastController?.getUrl())?.uriValue,
										cookies: cookies,
										html: await lastController?.getHtml(),
										title: await lastController?.getTitle()
									), sourceStackTrace);
								}
							)
						]
					),
					disableAutoBarHiding: true,
					body: SafeArea(
						child: InAppWebView(
							headlessWebView: headlessWebView,
							initialSettings: initialSettings,
							initialUrlRequest: initialUrlRequest,
							initialData: initialData,
							onWebViewCreated: onWebViewCreated,
							onLoadStop: onLoadStop,
							onLoadResource: onLoadResource,
							onNavigationResponse: onNavigationResponse,
							onReceivedError: onReceivedError,
							onReceivedServerTrustAuthRequest: onReceivedServerTrustAuthRequest,
							onConsoleMessage: kDebugMode ? (controller, msg) => print(msg) : null
						)
					)
				),
				settings: settings,
				useFullWidthGestures: gatewayName == _kDefaultGatewayName // Normal cloudflare should be OK
			));
			if (ret == null) {
				// User closed the page manually, block non-interactive cloudflare challenges for a while
				_allowNonInteractiveWebviewWhen = (
					timePasses: DateTime.now().add(const Duration(minutes: 15)),
					hostPasses: cookieUrl.host
				);
				throw CloudflareHandlerInterruptedException(gatewayName);
			}
			else if (ret.hasError) {
				Error.throwWithStackTrace(ret.error!, ret.stackTrace ?? StackTrace.current);
			}
			if (cookieUrl.host == _allowNonInteractiveWebviewWhen.hostPasses) {
				// Cloudflare passed on the previously-blocked host
				_allowNonInteractiveWebviewWhen = _initialAllowNonInteractiveWebvieWhen;
			}
			return ret.data as T;
		}
		finally {
			headlessWebView?.dispose();
		}
	});

	Future<_CloudflareResponse> _useWebviewForCloudflare({
		required Future<_CloudflareResponse?> Function(InAppWebViewController, Uri?, bool isCancelledMedia, int? statusCode) handler,
		bool skipHeadless = false,
		bool trustUnknownCerts = false,
		InAppWebViewInitialData? initialData,
		URLRequest? initialUrlRequest,
		required String userAgent,
		required Uri cookieUrl,
		required RequestPriority priority,
		String gatewayName = _kDefaultGatewayName,
		required StackTrace sourceStackTrace,
		CancelToken? cancelToken
	}) => runEphemerallyLocked(cookieUrl.topLevelHost, (wasLocked) async {
		if (wasLocked) {
			// I hope someone cleared it already, re-kick the request from the beginning
			return (uri: cookieUrl, content: null, statusCode: null);
		}
		return await _useWebview(
			handler: handler,
			skipHeadless: skipHeadless,
			trustUnknownCerts: trustUnknownCerts,
			initialData: initialData,
			initialUrlRequest: initialUrlRequest,
			userAgent: userAgent,
			cookieUrl: cookieUrl,
			priority: priority,
			gatewayName: gatewayName,
			site: site,
			sourceStackTrace: sourceStackTrace,
			cancelToken: cancelToken
		);
	}, cancelToken: cancelToken);

	static bool validateStatus(Response response) {
		if (response.retryBecauseCloudflare) {
			// Will be handled by RetryIfCloudflareInterceptor
			return true;
		}
		return response.requestOptions.validateStatus(response.statusCode);
	}

	@override
	Future<void> onRequestImpl(RequestOptions options, RequestInterceptorHandler handler) async {
		final redirectGateway = options.extra[kRedirectGateway] as ImageboardRedirectGateway?;
		if (options.cloudflare || redirectGateway != null) {
			final requestData = await _requestDataAsBytes(options);
			final data = await _useWebviewForCloudflare(
				handler: _buildHandler(options.uri),
				cookieUrl: options.uri,
				trustUnknownCerts: options.extra[kTrustUnknownCerts] == true,
				userAgent: options.headers['user-agent'] as String? ?? Settings.instance.userAgent,
				initialUrlRequest: URLRequest(
					url: WebUri.uri(options.uri),
					mainDocumentURL: WebUri.uri(options.uri),
					assumesHTTP3Capable: (enableQuic && Settings.instance.useHttp3) ? options.preferHttp3WithoutAltSvc : false,
					method: options.method,
					headers: {
						for (final h in options.headers.entries)
							if (h.value case String value)
								h.key: value,
						if (requestData != null)
							Headers.contentTypeHeader: requestData.contentType
					},
					body: requestData?.data
				),
				priority: options.priority,
				sourceStackTrace: options.sourceStackTrace ?? StackTrace.current,
				cancelToken: options.cancelToken,
				gatewayName: redirectGateway?.name ?? _kDefaultGatewayName
			);
			final newResponse = data.response(options);
			if (newResponse != null) {
				handler.resolve(newResponse, true);
				return;
			}
		}
		handler.next(options);
	}

	@override
	Future<void> onResponseImpl(Response response, ResponseInterceptorHandler handler) async {
		if (await _responseMatchesBlock(response)) {
			throw const CloudflareHandlerBlockedException();
		}
		if (await _responseMatches(response)) {
			if (!response.requestOptions.priority.shouldPopupCloudflare) {
				throw const CloudflareHandlerNotAllowedException();
			}
			final _CloudflareResponse data;
			final gateway = await site?.getRedirectGateway(response.redirects.tryLast?.location.fillInFrom(response.requestOptions.uri) ?? response.realUri, () => response.htmlTitle, () async => response.html);
			if (gateway != null) {
				// Start the request again
				// We need to ensure cookies are preserved in all navigation sequences
				final requestData = await _requestDataAsBytes(response.requestOptions);
				data = await _useWebviewForCloudflare(
					handler: _buildHandler(response.requestOptions.uri),
					cookieUrl: response.requestOptions.uri,
					trustUnknownCerts: response.requestOptions.extra[kTrustUnknownCerts] == true,
					userAgent: (response.requestOptions.headers['user-agent'] as String?) ?? Settings.instance.userAgent,
					skipHeadless: gateway.alwaysNeedsManualSolving,
					initialUrlRequest: URLRequest(
						url: WebUri.uri(response.requestOptions.uri),
						mainDocumentURL: WebUri.uri(response.requestOptions.uri),
						assumesHTTP3Capable: (enableQuic && Settings.instance.useHttp3) ? response.requestOptions.preferHttp3WithoutAltSvc : false,
						method: response.requestOptions.method,
						headers: {
							for (final h in response.requestOptions.headers.entries) h.key: h.value.toString(),
							if (requestData != null)
								Headers.contentTypeHeader: requestData.contentType
						},
						body: requestData?.data
					),
					priority: response.requestOptions.priority,
					gatewayName: gateway.name,
					sourceStackTrace: response.requestOptions.sourceStackTrace ?? StackTrace.current,
					cancelToken: response.requestOptions.cancelToken
				);
				}
				else {
				data = await _useWebviewForCloudflare(
					handler: _buildHandler(response.requestOptions.uri),
					cookieUrl: response.requestOptions.uri,
					trustUnknownCerts: response.requestOptions.extra[kTrustUnknownCerts] == true,
					userAgent: (response.requestOptions.headers['user-agent'] as String?) ?? Settings.instance.userAgent,
					initialData: InAppWebViewInitialData(
						data: await _bodyAsString(response.data),
						baseUrl: WebUri.uri(response.realUri.fillInFrom(response.requestOptions.uri))
					),
					priority: response.requestOptions.priority,
					sourceStackTrace: response.requestOptions.sourceStackTrace ?? StackTrace.current,
					cancelToken: response.requestOptions.cancelToken
				);
			}
			final newResponse = data.response(response.requestOptions);
			if (newResponse != null) {
				if (validateStatus(newResponse)) {
					handler.next(newResponse);
				}
				else {
					handler.reject(DioError(
						requestOptions: response.requestOptions,
						response: newResponse,
						type: DioErrorType.response,
						error: HTTPStatusException.fromResponse(newResponse)
					), true);
				}
				return;
			}
		}
		handler.next(response);
	}

	@override
	Future<void> onErrorImpl(DioError err, ErrorInterceptorHandler handler) async {
		if (err.type == DioErrorType.response &&
				err.response != null &&
				await _responseMatchesBlock(err.response!)) {
			throw  const CloudflareHandlerBlockedException();
		}
		if (err.type == DioErrorType.response &&
				err.response != null &&
				await _responseMatches(err.response!)) {
			if (!err.requestOptions.priority.shouldPopupCloudflare) {
				throw const CloudflareHandlerNotAllowedException();
			}
			final data = await _useWebviewForCloudflare(
				handler: _buildHandler(err.requestOptions.uri),
				cookieUrl: err.requestOptions.uri,
				trustUnknownCerts: err.requestOptions.extra[kTrustUnknownCerts] == true,
				userAgent: err.requestOptions.headers['user-agent'] as String? ?? Settings.instance.userAgent,
				initialData: InAppWebViewInitialData(
					data: await _bodyAsString(err.response?.data),
					baseUrl: WebUri.uri(err.response!.realUri.fillInFrom(err.requestOptions.uri))
				),
				priority: err.requestOptions.priority,
				sourceStackTrace: err.requestOptions.sourceStackTrace ?? StackTrace.current,
				cancelToken: err.requestOptions.cancelToken
			);
			final newResponse = data.response(err.requestOptions);
			if (newResponse != null) {
				if (validateStatus(newResponse)) {
					handler.resolve(newResponse, true);
				}
				else {
					handler.reject(DioError(
						requestOptions: err.requestOptions,
						response: newResponse,
						type: DioErrorType.response,
						error: HTTPStatusException.fromResponse(newResponse)
					), true);
				}
				return;
			}
		}
		handler.next(err);
	}
}

/// For requests that probably can't use cloudflare-cleared data
/// E.g. because null bytes are dropped in webview
class RetryIfCloudflareInterceptor extends InterceptorBase {
	final Dio client;
	RetryIfCloudflareInterceptor(this.client);
	@override
	Future<void> onResponseImpl(Response response, ResponseInterceptorHandler handler) async {
		if (response.retryBecauseCloudflare) {
			final response2 = await client.requestUri(
				response.redirects.tryLast?.location ?? response.requestOptions.uri,
				data: response.requestOptions.data,
				cancelToken: response.requestOptions.cancelToken,
				options: Options(
					method: response.requestOptions.method,
					headers: response.requestOptions.headers,
					extra: {
						...response.requestOptions.extra,
						kRetryIfCloudflare: false
					},
					responseType: response.requestOptions.responseType,
					contentType: response.requestOptions.contentType,
					validateStatus: response.requestOptions.validateStatus
				)
			);
			response2.redirects.insertAll(0, response.redirects);
			handler.next(response2);
		}
		else {
			handler.next(response);
		}
	}
}

Future<T> useCloudflareClearedWebview<T>({
	required ImageboardSite site,
	required Future<T> Function(InAppWebViewController, Uri?) handler,
	required Uri uri,
	String? userAgent,
	required RequestPriority priority,
	required String gatewayName,
	CancelToken? cancelToken,
	bool skipHeadless = false,
	Duration? headlessTime,
	bool assumesHTTP3Capable = false
}) async => (await CloudflareInterceptor._useWebview<Wrapper<T>>(
	handler: (controller, uri, isCancelledMedia, statusCode) async {
		if (isCancelledMedia) {
			// Not the point of useCloudflareClearedWebview
			return null;
		}
		return Wrapper(await handler(controller, uri));
	},
	cookieUrl: uri,
	userAgent: userAgent ?? Settings.instance.userAgent,
	initialUrlRequest: URLRequest(
		url: WebUri.uri(uri),
		mainDocumentURL: WebUri.uri(uri),
		assumesHTTP3Capable: assumesHTTP3Capable,
		method: 'GET',
		body: null
	),
	priority: priority,
	gatewayName: gatewayName,
	site: site,
	skipHeadless: skipHeadless,
	headlessTime: headlessTime ?? CloudflareInterceptor.kDefaultHeadlessTime,
	sourceStackTrace: StackTrace.current,
	cancelToken: cancelToken
)).value;