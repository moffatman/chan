import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:chan/main.dart';
import 'package:chan/services/attachment_cache.dart';
import 'package:chan/services/tree_batches.dart';
import 'package:chan/models/attachment.dart';
import 'package:chan/models/board.dart';
import 'package:chan/models/flag.dart';
import 'package:chan/models/post.dart';
import 'package:chan/models/search.dart';
import 'package:chan/models/thread.dart';
import 'package:chan/pages/board.dart';
import 'package:chan/pages/master_detail.dart';
import 'package:chan/pages/thread.dart';
import 'package:chan/pages/web_image_picker.dart';
import 'package:chan/services/bytes.dart';
import 'package:chan/services/cookies.dart';
import 'package:chan/services/filtering.dart';
import 'package:chan/services/imageboard.dart';
import 'package:chan/services/incognito.dart';
import 'package:chan/services/json_cache.dart';
import 'package:chan/services/media.dart';
import 'package:chan/services/network_logging.dart';
import 'package:chan/services/pick_attachment.dart';
import 'package:chan/services/settings.dart';
import 'package:chan/services/soundposts.dart';
import 'package:chan/services/thread_watcher.dart';
import 'package:chan/services/tls.dart';
import 'package:chan/services/util.dart';
import 'package:chan/sites/imageboard_site.dart';
import 'package:chan/widgets/shareable_posts.dart';
import 'package:chan/widgets/util.dart';
import 'package:cookie_jar/cookie_jar.dart';
import 'package:crypto/crypto.dart' show md5;
import 'package:extended_image_library/extended_image_library.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as webview;
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:chan/util.dart';
part 'persistence.g.dart';

const _conversionsDir = 'conversions';
const _imagesDir = 'images';
const _knownCacheDirs = {
	AttachmentCache.folder: Persistence.cachedMediaLabel,
	_conversionsDir: 'Converted media',
	_imagesDir: 'Network images',
	'spancache': 'Decoded posts',
	'inboxcache': 'Files picked for posting',
	'webpickercache': 'Images picked from web'
};

const _boxPrefix = '';
const _backupBoxPrefix = 'backup_';
const _backupUpdateDuration = Duration(minutes: 10);

class UriFields {
	static String getValueOnUri(Uri x) => x.toString();
	static const value = ReadOnlyHiveFieldAdapter<Uri, String>(
		getter: getValueOnUri,
		fieldNumber: 0,
		fieldName: 'value',
		merger: PrimitiveMerger()
	);
}

class UriAdapter extends TypeAdapter<Uri> {
	const UriAdapter();

	static const int kTypeId = 12;

	@override
	final typeId = kTypeId;

	@override
	final fields = const {
		0: UriFields.value
	};

	@override
	Uri read(BinaryReader reader) {
		var str = reader.readString();
		return Uri.parse(str);
	}

	@override
	void write(BinaryWriter writer, Uri obj) {
		writer.writeString(obj.toString());
	}
}

const _maxAutosavedIdsPerBoard = 250;
const _maxHiddenIdsPerBoard = 1000;

const _deletedRatio = 0.15;
const _deletedThreshold = 60;

/// Default compaction strategy compacts if 15% of total values and at least 60
/// values have been deleted
bool defaultCompactionStrategy(int entries, int deletedEntries) {
  return deletedEntries > _deletedThreshold &&
      deletedEntries / entries > _deletedRatio;
}

class DurationFields {
	static int getMicroseconds(Duration x) => x.inMicroseconds;
	static const microseconds = ReadOnlyHiveFieldAdapter<Duration, int>(
		getter: getMicroseconds,
		fieldNumber: 0,
		fieldName: 'microseconds',
		merger: PrimitiveMerger()
	);
}

class DurationAdapter extends TypeAdapter<Duration> {
	const DurationAdapter();

	static const int kTypeId = 39;

	@override
	final int typeId = kTypeId;

	@override
	final fields = const {
		0: DurationFields.microseconds
	};

	@override
  Duration read(BinaryReader reader) {
		return Duration(microseconds: reader.readInt());
  }

  @override
  void write(BinaryWriter writer, Duration obj) {
    writer.writeInt(obj.inMicroseconds);
  }
}

enum SpamFilterStatus {
	never,
	recently,
	currently
}

class BoxAndObjectListenable<T extends Listenable, B extends Box<T>> extends ValueListenable<T?> {
  final B box;

  final dynamic key;

  final List<VoidCallback> _listeners = [];

  StreamSubscription? _subscription;

	T? _value;

  BoxAndObjectListenable(this.box, this.key) : _value = box.get(key);

	void _listener(BoxEvent event) {
		if (key == event.key) {
			final oldValue = _value;
			final newValue = _value = box.get(key);
			if (!identical(oldValue, newValue)) {
				if (oldValue != null) {
					_listeners.forEach(oldValue.removeListener);
				}
				if (newValue != null) {
					_listeners.forEach(newValue.addListener);
				}
			}
			for (final listener in _listeners) {
				listener();
			}
		}
	}

  @override
  void addListener(VoidCallback listener) {
    if (_listeners.isEmpty) {
			_subscription = box.watch().listen(_listener);
    }
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
		_value?.removeListener(listener);

    if (_listeners.isEmpty) {
      _subscription?.cancel();
      _subscription = null;
    }
  }

  @override
  T? get value => _value;
}

class Persistence extends ChangeNotifier {
	final String imageboardKey;
	Persistence(this.imageboardKey);
	static late final Box<PersistentThreadState> sharedThreadStateBox;
	static final _sharedThreadStateListenable = EasyListenable();
	static Listenable get sharedThreadStateListenable => _sharedThreadStateListenable;
	static final _sharedThreadStateStream = StreamController<PersistentThreadState>.broadcast();
	static Stream<PersistentThreadState> get sharedThreadStateStream => _sharedThreadStateStream.stream;
	static late final Box<ImageboardBoard> sharedBoardsBox;
	static late final LazyBox<Thread> sharedThreadsBox;
	static final _threadsFileLock = EphemeralLockOwner<String>();
	static final _loadThreadDebouncer = EasyDebouncer<String, Thread?>();
	static final _ensureThreadLoadedDebouncer = EasyDebouncer<PersistentThreadState, Thread?>();
	Map<String, SavedAttachment> get savedAttachments => settings.savedAttachmentsBySite[imageboardKey]!;
	Map<String, SavedPost> get savedPosts => settings.savedPostsBySite[imageboardKey]!;
	static PersistentRecentSearches get recentSearches => settings.recentSearches;
	PersistentBrowserState get browserState => settings.browserStateBySite[imageboardKey]!;
	static List<PersistentBrowserTab> get tabs => settings.tabs;
	static int get currentTabIndex => settings.currentTabIndex;
	static set currentTabIndex(int setting) {
		settings.currentTabIndex = setting;
	}
	final savedAttachmentsListenable = EasyListenable();
	final savedPostsListenable = EasyListenable();
	static late final SavedSettings settings;
	static late final Directory temporaryDirectory;
	static late final Directory documentsDirectory;
	static final Set<String> alreadyExistingBoxes = {};
	static late final Directory conversionCacheDirectory;
	static Directory get _sessionDirectory => temporaryDirectory.dir('chance-temp');

	static Future<Directory> createTemporaryDirectory() async {
		await _sessionDirectory.create(recursive: true);
		return _sessionDirectory.createTemp();
	}

	static Directory get inboxCacheDirectory => temporaryDirectory.dir('inboxcache');

	static Future<Directory> createInboxDirectory() async {
		// Give each pick a different path, otherwise we might get a stale cached image.
		await inboxCacheDirectory.create(recursive: true);
		return inboxCacheDirectory.createTemp();
	}

	static late final Directory spanCacheDirectory;
	static late final Directory savedAttachmentsDirectory;
	static late final CookieJar wifiCookies;
	static late final CookieJar cellularCookies;
	static CookieJar get currentCookies {
		if (Settings.instance.isConnectedToWifiForCookies) {
			return wifiCookies;
		}
		return cellularCookies;
	}
	static CookieJar get nonCurrentCookies {
		if (Settings.instance.isConnectedToWifiForCookies) {
			return cellularCookies;
		}
		return wifiCookies;
	}
	static final globalTabMutator = EasyListenable();
	static final recentSearchesListenable = EasyListenable();
	static const settingsBoxName = 'settings';
	static const settingsBoxKey = 'settings';
	static const sharedThreadStatesBoxName = 'threadstates';
	static const sharedBoardsBoxName = 'boards';
	static const sharedThreadsBoxName = 'threads';
	static const savedAttachmentsDir = 'saved_attachments';
	static const fontsDir = 'ttf';
	static late final DateTime appLaunchTime;
	static DateTime lastAppUseTime = DateTime(2000);
	static (String?, ThreadIdentifier?)? _threadIdToBumpInHistory;

	static Future<Box<T>> _openBoxWithBackup<T>(String name, {
		CompactionStrategy compactionStrategy = defaultCompactionStrategy,
		bool syncIO = false
	}) async {
		final boxName = '$_boxPrefix$name';
		final boxPath = documentsDirectory.child('$boxName.hive');
		final backupBoxName = '$_backupBoxPrefix$name';
		final backupBoxPath = documentsDirectory.child('$backupBoxName.hive');
		Box<T> box;
		try {
			box = await Hive.openBox<T>(boxName, compactionStrategy: compactionStrategy, crashRecovery: false, syncIO: syncIO);
			if (await File(boxPath).exists()) {
				box.protectWrite(() async {
					await File(boxPath).copy(backupBoxPath);
				});
			}
		}
		catch (e, st) {
			if (await File(backupBoxPath).exists()) {
				print('Attempting to handle $e opening some Box<$T> by restoring backup');
				print(st);
				final backupTime = (await File(backupBoxPath).stat()).modified;
				if (await File(boxPath).exists()) {
					await File(boxPath).copy(documentsDirectory.child('$boxName.broken.hive'));
					await File(backupBoxPath).copy(boxPath);
				}
				box = await Hive.openBox<T>(boxName, compactionStrategy: compactionStrategy);
				Future.delayed(const Duration(seconds: 5), () {
					alertError(ImageboardRegistry.instance.context!, 'Database corruption\nDatabase was restored to backup from $backupTime (${formatRelativeTime(backupTime)} ago)', null);
				});
			}
			else {
				rethrow;
			}
		}
		return box;
	}

	static Future<LazyBox<T>> _openLazyBoxWithBackup<T>(String name, {
		CompactionStrategy compactionStrategy = defaultCompactionStrategy,
		bool gzip = false,
		bool syncIO = false
	}) async {
		final boxName = '$_boxPrefix$name';
		final boxPath = documentsDirectory.child('$boxName.hive');
		final backupBoxName = '$_backupBoxPrefix$name';
		final backupBoxPath = documentsDirectory.child('$backupBoxName.hive${gzip ? '.gz' : ''}');
		LazyBox<T> box;
		bool backupCorrupted = false;
		try {
			box = await Hive.openLazyBox<T>(boxName, compactionStrategy: compactionStrategy, crashRecovery: false, syncIO: syncIO);
			_backupBox(box, backupBoxPath, gzip: gzip);
		}
		catch (e, st) {
			if (await File(backupBoxPath).exists()) {
				print('Attempting to handle $e opening some Box<$T> by restoring backup');
				print(st);
				final backupTime = (await File(backupBoxPath).stat()).modified;
				if (await File(boxPath).exists()) {
					await File(boxPath).copy(documentsDirectory.child('$boxName.broken.hive'));
					if (gzip) {
						try {
							await copyUngzipped(backupBoxPath, boxPath);
						}
						on FormatException {
							// Backup box is corrupted
							backupCorrupted = true;
							await File(backupBoxPath).rename(documentsDirectory.child('$backupBoxName.broken.hive.gz'));
							await File(boxPath).delete();
						}
					}
					else {
						await File(backupBoxPath).copy(boxPath);
					}
				}
				box = await Hive.openLazyBox<T>(boxName, compactionStrategy: compactionStrategy);
				Future.delayed(const Duration(seconds: 5), () {
					String message = 'Database corruption\n';
					if (backupCorrupted) {
						message += 'The backup was also corrupted. Data may have been permanently lost.';
					}
					else {
						message += 'Database was restored to backup from $backupTime (${formatRelativeTime(backupTime)} ago)';
					}
					alertError(ImageboardRegistry.instance.context!, message, null);
				});
			}
			else {
				rethrow;
			}
		}
		return box;
	}

	static Future<void> _backupBox<T>(BoxBase<T> box, String backupBoxPath, {bool gzip = false}) async {
		final boxPath = box.path;
		if (boxPath != null && await File(boxPath).exists()) {
			await box.protectWrite(() async {
				if (gzip) {
					await copyGzipped(boxPath, backupBoxPath);
				}
				else {
					await File(boxPath).copy(backupBoxPath);
				}
			});
		}
		else {
			print('Box not found on disk: $boxPath');
		}
	}

	static void _startBoxBackupTimer<T>(BoxBase<T> box, String name, {bool gzip = false}) {
		final backupBoxName = '$_backupBoxPrefix$name';
		final backupBoxPath = documentsDirectory.child('$backupBoxName.hive${gzip ? '.gz' : ''}');
		Timer.periodic(_backupUpdateDuration, (_) async {
			if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
				await _backupBox(box, backupBoxPath, gzip: gzip);
			}
		});
	}

	static bool get doesCachedThreadBoxExist {
		try {
			final dir = documentsDirectory.path;
			for (final path in [
				'$dir/$sharedThreadsBoxName.hive',
				'$dir/$_backupBoxPrefix$sharedThreadsBoxName.hive.gz'
			]) {
				final file = File(path);
				if (file.existsSync()) {
					return true;
				}
			}
		}
		catch (_) { }
		return false;
	}

	static Future<void> deleteCachedThreadBoxAndBackup() async {
		final dir = (await getApplicationDocumentsDirectory()).path;
		for (final path in [
			'$dir/$sharedThreadsBoxName.hive',
			'$dir/$_backupBoxPrefix$sharedThreadsBoxName.hive.gz'
		]) {
			final file = File(path);
			if (await file.exists()) {
				await file.delete();
			}
		}
	}

	static bool isThreadCached(String imageboardKey, String board, int id) {
		return sharedThreadsBox.containsKey('$imageboardKey/${board.toLowerCase()}/$id');
	}

	static const _kUseSpanCache = true;

	static Future<Thread?> getCachedThread(String imageboardKey, String board, int id, {bool syncIO = false}) {
		final b = board.toLowerCase();
		final key = '$imageboardKey/$b/$id';
		return _loadThreadDebouncer.debounce(key, () async {
			return await _threadsFileLock.protect(key, (_) async {
				final ret = await sharedThreadsBox.get(key, syncIO: syncIO);
				if (ret != null && _kUseSpanCache) {
					final file = spanCacheDirectory.dir(imageboardKey).dir(b).file('$id.bin');
					if (file.existsSync()) {
						try {
							final bytes = file.readAsBytesSync();
							final reader = ByteReader(bytes);
							ret.restoreSpans(reader);
						}
						catch (e, st) {
							Future.error(e, st);
						}
					}
				}
				return ret;
			});
		});
	}

	static Future<void> _writeSpanCache(String imageboardKey, String b, int id, Thread thread) async {
		if (!_kUseSpanCache) {
			return;
		}
		try {
			final dir = spanCacheDirectory.dir(imageboardKey).dir(b);
			dir.createSync(recursive: true);
			final builder = BytesBuilder(copy: false);
			thread.writeSpans(builder);
			final file = dir.file('$id.bin');
			await file.writeAsBytes(builder.takeBytes());
		}
		catch (e, st) {
			Future.error(e, st);
		}
	}

	static Future<void> setCachedThread(String imageboardKey, String board, int id, Thread? thread) async {
		final b = board.toLowerCase();
		final key = '$imageboardKey/$b/$id';
		return _threadsFileLock.protect(key, (_) async {
			if (thread != null) {
				await sharedThreadsBox.put(key, thread);
				await _writeSpanCache(imageboardKey, b, id, thread);
			}
			else {
				await sharedThreadsBox.delete(key);
				final file = spanCacheDirectory.dir(imageboardKey).dir(b).file('$id.bin');
				if (await file.exists()) {
					await file.delete();
				}
			}
		});
	}

	Listenable listenForThreadChanges(ThreadIdentifier thread) {
		return sharedThreadsBox.listenable(keys: ['$imageboardKey/${thread.board.toLowerCase()}/${thread.id}']);
	}

	static void ensureTemporaryDirectoriesExist() {
		conversionCacheDirectory.createSync(recursive: true);
		spanCacheDirectory.createSync(recursive: true);
		temporaryDirectory.dir(_imagesDir).createSync(recursive: true);
	}

	static Future<void> initializeHive({bool forTesting = false}) async {
		if (forTesting) {
			Hive.init(Directory.systemTemp.path);
		}
		else {
			await Hive.initFlutter();
		}
		Hive.registerAdapter(const PostAdapter());
		Hive.registerAdapter(const PostSpanFormatAdapter());
		Hive.registerAdapter(const ImageboardBoardAdapter());
		Hive.registerAdapter(const UriAdapter());
		Hive.registerAdapter(const AttachmentAdapter());
		Hive.registerAdapter(const AttachmentTypeAdapter());
		Hive.registerAdapter(const PersistentThreadStateAdapter());
		Hive.registerAdapter(const PostReceiptAdapter());
		Hive.registerAdapter(const ColorAdapter());
		Hive.registerAdapter(const SavedThemeAdapter());
		Hive.registerAdapter(const TristateSystemSettingAdapter());
		Hive.registerAdapter(const AutoloadAttachmentsSettingAdapter());
		Hive.registerAdapter(const ThreadSortingMethodAdapter());
		Hive.registerAdapter(const CatalogVariantAdapter());
		Hive.registerAdapter(const ThreadVariantAdapter());
		Hive.registerAdapter(const ContentSettingsAdapter());
		Hive.registerAdapter(const PostDisplayFieldAdapter());
		Hive.registerAdapter(const SettingsQuickActionAdapter());
		Hive.registerAdapter(const WebmTranscodingSettingAdapter());
		Hive.registerAdapter(const SavedSettingsAdapter());
		Hive.registerAdapter(const ImageboardFlagAdapter());
		Hive.registerAdapter(const ImageboardMultiFlagAdapter());
		Hive.registerAdapter(const ThreadAdapter());
		Hive.registerAdapter(const ImageboardArchiveSearchQueryAdapter());
		Hive.registerAdapter(const PostTypeFilterAdapter());
		Hive.registerAdapter(const MediaFilterAdapter());
		Hive.registerAdapter(const PostDeletionStatusFilterAdapter());
		Hive.registerAdapter(const PersistentRecentSearchesAdapter());
		Hive.registerAdapter(const SavedAttachmentAdapter());
		Hive.registerAdapter(const SavedPostAdapter());
		Hive.registerAdapter(const ThreadIdentifierAdapter());
		Hive.registerAdapter(const PersistentBrowserTabAdapter());
		Hive.registerAdapter(const ThreadWatchAdapter());
		Hive.registerAdapter(const BoardWatchAdapter());
		Hive.registerAdapter(const PersistentBrowserStateAdapter());
		Hive.registerAdapter(const WebImageSearchMethodAdapter());
		Hive.registerAdapter(const GallerySavePathOrganizingAdapter());
		Hive.registerAdapter(const MediaScanAdapter());
		Hive.registerAdapter(const DurationAdapter());
		Hive.registerAdapter(const EfficientlyStoredIntSetAdapter());
		Hive.registerAdapter(const PostSortingMethodAdapter());
		Hive.registerAdapter(const ShareablePostsStyleAdapter());
		Hive.registerAdapter(const ImagePeekingSettingAdapter());
		Hive.registerAdapter(const MouseModeQuoteLinkBehaviorAdapter());
		Hive.registerAdapter(const DrawerModeAdapter());
		Hive.registerAdapter(const ImageboardBoardFlagAdapter());
		Hive.registerAdapter(const DraftPostAdapter());
		Hive.registerAdapter(const ImageboardPollRowAdapter());
		Hive.registerAdapter(const ImageboardPollAdapter());
		Hive.registerAdapter(const TlsClientHelloAdapter());
		Hive.registerAdapter(const DraftPostFileAdapter());
	}

	static Future<void> initializeForTesting() async {
		wifiCookies = DefaultCookieJar();
		cellularCookies = DefaultCookieJar();
		await initializeHive(forTesting: true);
		sharedThreadStateBox = await Hive.openBox(sharedThreadStatesBoxName, backend: StorageBackendMemory(null, null));
		sharedThreadsBox = await Hive.openLazyBox(sharedThreadsBoxName, backend: StorageBackendMemory(null, null));
		sharedBoardsBox = await Hive.openBox(sharedBoardsBoxName, backend: StorageBackendMemory(null, null));
		final settingsBox = await Hive.openBox<SavedSettings>(settingsBoxName, backend: StorageBackendMemory(null, null));
		settings = settingsBox.get(settingsBoxKey, defaultValue: SavedSettings(
			useInternalBrowser: true
		))!;
	}

	/// We used to store cookies in temp dir. Move them to documents dir.
	static Future<FileStorage> _maybeMigrateCookieStorage(String suffix) async {
		final oldTemp = isDesktop() ? temporaryDirectory.parent : temporaryDirectory;
		final oldParent = '${oldTemp.path}$suffix';
		final newParent = '${documentsDirectory.path}$suffix';
		final dummyJar = PersistCookieJar();
		// ignore: invalid_use_of_visible_for_testing_member
		final dummyStorage = FileStorage.test(oldParent);
		await dummyStorage.init(dummyJar.persistSession, dummyJar.ignoreExpires);
		// ignore: invalid_use_of_visible_for_testing_member
		final oldDir = Directory(dummyStorage.currentDirectory);
		if (await oldDir.exists()) {
			print('Moving $oldDir to:');
			await oldDir.copy('$newParent/${oldDir.basename}');
			await oldDir.delete(recursive: true);
		}
		return FileStorage(newParent);
	}

	static Future<void> initializeDirectories() async {
		final temp = (await getTemporaryDirectory()).absolute;
		// The temporary directory is shared between applications on desktop.
		temporaryDirectory = isDesktop() ? temp.dir('chance') : temp;
		await temporaryDirectory.create(recursive: true);
		if (isDesktop()) {
			// webmcache moves later, once we can update drafts.
			for (final name in [
				cacheImageFolderName,
				'spancache',
				'httpcache',
				'sharecache'
			]) {
				final source = temp.dir(name);
				final target = temporaryDirectory.dir(name);
				if (await FileSystemEntity.type(source.path, followLinks: false) == FileSystemEntityType.directory &&
						!await target.exists()) {
					try {
						await source.rename(target.path);
					}
					on FileSystemException catch (e) {
						print('Could not move $source: $e');
					}
				}
			}
		}
		cacheImagesDirectory = temporaryDirectory.dir(_imagesDir);
		if (await _sessionDirectory.exists()) {
			// This data is always useless upon app relaunch
			try {
				await _sessionDirectory.delete(recursive: true);
			}
			on FileSystemException catch (e) {
				print('Could not delete $_sessionDirectory: $e');
			}
		}
		conversionCacheDirectory = temporaryDirectory.dir(_conversionsDir);
		spanCacheDirectory = temporaryDirectory.dir('spancache');
		ensureTemporaryDirectoriesExist();
		documentsDirectory = await getApplicationDocumentsDirectory();
		for (final file in documentsDirectory.listSync()) {
			if (file.path.endsWith('.hive')) {
				alreadyExistingBoxes.add(FileBasename.get(file.path).toLowerCase());
			}
		}
		savedAttachmentsDirectory = documentsDirectory.dir(savedAttachmentsDir);
	}

	static Future<void> initializeStatic() async {
		appLaunchTime = DateTime.now();
		try {
			// Boxes were always saved as lowercase, but backups may have been
			// upper case in the past. Just correct all '*.hive*' to be lower case.
			for (final doc in documentsDirectory.listSync()) {
				final filename = doc.basename;
				if (!filename.contains('.hive')) {
					continue;
				}
				final lowerCase = filename.toLowerCase();
				if (lowerCase == filename) {
					continue;
				}
				doc.renameSync(doc.path.replaceFirst('/$filename', '/$lowerCase'));
			}
		}
		catch (e, st) {
			Future.error(e, st);
		}
		final wifiCookies1 = wifiCookies = PersistCookieJar(
			cookieParser: MyCookie.fromSetCookieValue,
			storage: await _maybeMigrateCookieStorage('')
		);
		await wifiCookies1.forceInit();
		final cellularCookies1 = cellularCookies = PersistCookieJar(
			cookieParser: MyCookie.fromSetCookieValue,
			storage: await _maybeMigrateCookieStorage('/cellular')
		);
		await cellularCookies1.forceInit();
		await savedAttachmentsDirectory.create(recursive: true);
		final settingsBox = await _openBoxWithBackup<SavedSettings>(settingsBoxName, compactionStrategy: (int entries, int deletedEntries) {
			return deletedEntries > 5;
		}, syncIO: true);
		settings = settingsBox.get(settingsBoxKey, defaultValue: SavedSettings(
			useInternalBrowser: true
		))!;
		// Copy old values
		JsonCache.instance.embedRegexes.value = settings.deprecatedEmbedRegexes;
		JsonCache.instance.sites.value = settings.contentSettings.deprecatedSites;
		unawaited(_clearOrphanedSavedAttachments());
		settings.launchCount++;
		_startBoxBackupTimer(settingsBox, settingsBoxName);
		final sharedThreadStateFuture = () async {
			sharedThreadStateBox = await _openBoxWithBackup<PersistentThreadState>(sharedThreadStatesBoxName, syncIO: true);
		}();
		final sharedBoardsFuture = () async {
			sharedBoardsBox = await _openBoxWithBackup<ImageboardBoard>(sharedBoardsBoxName, syncIO: true);
		}();
		final sharedThreadsFuture = () async {
			sharedThreadsBox = await _openLazyBoxWithBackup<Thread>(sharedThreadsBoxName, gzip: true, syncIO: true);
		}();
		// Open in parallel
		await Future.wait([
			sharedThreadStateFuture,
			sharedBoardsFuture,
			sharedThreadsFuture
		]);
		// Don't need to manage subscription, this is static
		sharedThreadStateBox.watch().listen((e) {
			_sharedThreadStateListenable.didUpdate();
			if (e.value case PersistentThreadState state) {
				_sharedThreadStateStream.add(state);
			}
		});
		lastAppUseTime = sharedThreadStateBox.values.fold(appLaunchTime.subtract(const Duration(seconds: 1)), (d, s) {
			if (s.lastOpenedTime.isBefore(d)) {
				return s.lastOpenedTime;
			}
			return d;
		});
		_startBoxBackupTimer(sharedThreadStateBox, sharedThreadStatesBoxName);
		_startBoxBackupTimer(sharedBoardsBox, sharedBoardsBoxName);
		if (sharedBoardsBox.isEmpty) {
			// First launch on new version
			Future.delayed(const Duration(milliseconds: 50), () => splashStage.value ??= 'Migrating...');
		}
		_startBoxBackupTimer(sharedThreadsBox, sharedThreadsBoxName, gzip: true);
		for (final tab in tabs) {
			final board = tab.board;
			if (board != null &&
			    ((tab.deprecatedDraftThread?.isNotEmpty ?? false) ||
					 (tab.deprecatedDraftOptions?.isNotEmpty ?? false) ||
					 (tab.deprecatedDraftSubject?.isNotEmpty ?? false) ||
					 (tab.deprecatedDraftFilePath?.isNotEmpty ?? false))) {
				tab.draft = DraftPost(
					board: board,
					threadId: null,
					name: null,
					options: tab.deprecatedDraftOptions,
					text: tab.deprecatedDraftThread ?? '',
					subject: tab.deprecatedDraftSubject,
					files: [
						if (tab.deprecatedDraftFilePath case String path) DraftPostFile(
							path: path
						)
					],
					useLoginSystem: null
				);
				tab.deprecatedDraftThread = '';
				tab.deprecatedDraftOptions = '';
				tab.deprecatedDraftSubject = '';
				tab.deprecatedDraftFilePath = null;
			}
		}
		if (settings.homeImageboardKey != null) {
			currentTabIndex = 0;
		}
		if (settings.homeImageboardKey != null && settings.homeImageboardKey != tabs.first.imageboardKey) {
			// Open at some other board switcher
			_threadIdToBumpInHistory = (tabs.first.imageboardKey, tabs.first.thread);
			tabs.first.imageboardKey = settings.homeImageboardKey;
			tabs.first.board = null; // settings.initialBoardName will be handled in specific initialize() below
			tabs.first.thread = null;
		}
		if (!settings.appliedMigrations.contains('ps')) {
			Future.delayed(const Duration(milliseconds: 50), () => splashStage.value ??= 'Migrating...');
			// ps = "post sorting", need to nullify it to allow taking default from site
			for (final threadState in sharedThreadStateBox.values) {
				if (threadState.postSortingMethod == PostSortingMethod.none) {
					threadState.postSortingMethod = null;
					await threadState.save();
				}
			}
			settings.appliedMigrations.add('ps');
			await settings.save();
		}
		if (!settings.appliedMigrations.contains('sf')) {
			Future.delayed(const Duration(milliseconds: 50), () => splashStage.value ??= 'Migrating...');
			// sf = "spam filter", invalidate previous IPs as it had some false positives
			for (final threadState in sharedThreadStateBox.values) {
				bool modified = false;
				for (final receipt in threadState.receipts) {
					if (receipt.spamFiltered && receipt.ip != null) {
						receipt.ip = 'x${receipt.ip}';
						modified = true;
					}
				}
				if (modified) {
					await threadState.save();
				}
			}
			settings.appliedMigrations.add('sf');
			await settings.save();
		}
		if (!settings.appliedMigrations.contains('bB')) {
			Future.delayed(const Duration(milliseconds: 50), () => splashStage.value ??= 'Migrating...');
			// bB = board capitalization. They were stored with mixed caps before
			for (final pair in sharedBoardsBox.toMap().entries) {
				// This kind of mangles the greek letter boards on lainchan.
				// But I guess they wouldn't reuse the same letter.
				final lowerCase = pair.key.toString().toLowerCase();
				if (pair.key != lowerCase) {
					// Need to migrate it
					await sharedBoardsBox.delete(pair.key);
					await sharedBoardsBox.put(lowerCase, pair.value);
				}
			}
			await sharedBoardsBox.flush();
			for (final pair in sharedThreadStateBox.toMap().entries) {
				final lowerCase = pair.key.toString().toLowerCase();
				if (pair.key != lowerCase) {
					await sharedThreadStateBox.delete(pair.key);
					await sharedThreadStateBox.put(lowerCase, pair.value);
				}
			}
			await sharedThreadStateBox.flush();
			for (final key in sharedThreadsBox.keys.toList(growable: false)) {
				final lowerCase = key.toString().toLowerCase();
				if (key != lowerCase) {
					final val = await sharedThreadsBox.get(key);
					if (val != null) {
						await sharedThreadsBox.delete(key);
						await sharedThreadsBox.put(key, val);
					}
				}
			}
			await sharedThreadsBox.flush();
			settings.appliedMigrations.add('bB');
			await settings.save();
		}
		if (!settings.appliedMigrations.contains('bB2')) {
			for (final browserState in settings.browserStateBySite.values) {
				_fixBoardKeyList(browserState.favouriteBoards);
				_fixBoardKeyMap(browserState.hiddenIds);
				_fixBoardKeyMap(browserState.autosavedIds);
				_fixBoardKeyMap(browserState.catalogVariants);
				_fixBoardKeyMap(browserState.postingNames);
				_fixBoardKeyMap(browserState.useCatalogGridPerBoard);
				_fixBoardKeyMap(browserState.overrideShowIds);
				_fixBoardKeyMap(browserState.autowatchedIds);
				_fixBoardKeyMap(browserState.postSortingMethodPerBoard);
				_fixBoardKeyMap(browserState.downloadSubfoldersPerBoard);
			}
			settings.appliedMigrations.add('bB2');
			await settings.save();
		}
	}

	/// These are not really safely lowercase when read from disk. rewrite them.
	static void _fixBoardKeyList<T>(List<BoardKey> list) {
		for (int i = 0; i < list.length; i++) {
			final lowerCase = list[i].s.toLowerCase();
			if (list[i].s != lowerCase) {
				list[i] = BoardKey(lowerCase);
			}
		}
	}
	static void _fixBoardKeyMap<T>(Map<BoardKey, T> map) {
		for (final pair in map.entries.toList(growable: false)) {
			final lowerCase = pair.key.s.toLowerCase();
			if (pair.key.s != lowerCase) {
				map.remove(pair.key);
				map[BoardKey(lowerCase)] = pair.value;
			}
		}
	}

	static void ensureSane() {
		if (tabs.isEmpty) {
			tabs.add(PersistentBrowserTab());
		}
		if (currentTabIndex >= tabs.length) {
			currentTabIndex = 0;
		}
	}

	static Stream<FileSystemEntity> _clearableCacheRoots({required bool includeAttachments}) async* {
		if (includeAttachments) {
			yield AttachmentCache.temporary;
		}
		yield* temporaryDirectory.list(followLinks: false).where((f) =>
			f.basename != AttachmentCache.folder && f.path != _sessionDirectory.path);
	}

	static const cachedMediaLabel = 'Cached media';

	static Future<Map<String, int>> getFilesystemCacheSizes() async {
		final folderSizes = <String, int>{};
		await for (final root in _clearableCacheRoots(includeAttachments: true)) {
			final label = _knownCacheDirs[root.basename] ?? 'Other';
			final files = root is Directory ? root.list(recursive: true, followLinks: false) : Stream.value(root);
			await for (final file in files.handleError((_) {}, test: (e) => e is PathNotFoundException)) {
				if (file is! File) {
					continue;
				}
				final size = (await file.stat()).size;
				if (size > 0) {
					folderSizes[label] = (folderSizes[label] ?? 0) + size;
				}
			}
			if (root.basename == AttachmentCache.folder) {
				AttachmentCache.temporaryBytes.value = folderSizes[label] ?? 0;
			}
		}
		return folderSizes;
	}

	static Future<void> _clearOrphanedSavedAttachments() async {
		final ignorePaths = settings.savedAttachmentsBySite.values.expand((sas) => sas.values.map((sa) => sa.file.path)).toSet();
		await for (final child in savedAttachmentsDirectory.list()) {
			if (ignorePaths.contains(child.path)) {
				continue;
			}
			final stat = await child.stat();
			if (stat.type == FileSystemEntityType.file) {
				print('Deleting orphaned saved attachment: ${child.path}');
				await child.delete();
			}
		}
	}

	static Future<void> _migrateLegacyAttachmentCache() async {
		final temp = temporaryDirectory;
		final legacyImages = temp.dir(cacheImageFolderName);
		final legacyConversionDirectory = (isDesktop() ? temp.parent : temp).dir('webmcache');
		final migrateImages = await legacyImages.exists();
		final migrateConversions = await legacyConversionDirectory.exists();
		final downloads = temp.dir('httpcache');
		// Earlier releases put httpcache inside webmcache.
		final nestedDownloads = legacyConversionDirectory.dir('httpcache');
		final downloadDirectories = [
			if (await downloads.exists()) downloads,
			if (await nestedDownloads.exists()) nestedDownloads
		];
		if (downloadDirectories.isEmpty && !migrateImages && !migrateConversions) {
			return;
		}

		// Drafts store absolute paths. Keep their files when the old caches move.
		Future<void> migrateDrafts(HiveObjectMixin owner, Iterable<DraftPost> drafts) async {
			bool changed = false;
			for (final file in drafts.expand((draft) => draft.files)) {
				if (p.isWithin(legacyConversionDirectory.path, file.path) && await File(file.path).exists()) {
					final inbox = await createInboxDirectory();
					final copy = await File(file.path).copy(inbox.file(file.basename).path);
					file.path = copy.path;
					changed = true;
				}
			}
			if (changed) {
				await owner.save();
			}
		}

		if (migrateConversions) {
			await migrateDrafts(settings, [
				...tabs.tryMap((tab) => tab.draft),
				...settings.browserStateBySite.values.expand((state) => state.outbox)
			]);
			for (final state in sharedThreadStateBox.values) {
				if (state.draft != null) {
					await migrateDrafts(state, [state.draft!]);
				}
			}
		}

		final conversionTargetsByPath = <String, CacheTarget?>{};

		Future<void> moveToAttachmentCache(CacheTarget target, File source) async {
			final destination = AttachmentCache.file(target);
			if (await destination.exists()) {
				return;
			}
			await destination.parent.create(recursive: true);
			await source.rename(destination.path);
		}

		Future<void> migrateAttachment(String imageboardKey, Attachment attachment) async {
			if (migrateImages && attachment.type == AttachmentType.image) {
				final file = legacyImages.file(keyToMd5(attachment.url));
				if (await file.exists()) {
					await moveToAttachmentCache(AttachmentCache.target(imageboardKey, attachment), file);
				}
				return;
			}
			if (!attachment.type.usesVideoPlayer || (downloadDirectories.isEmpty && !migrateConversions)) {
				return;
			}
			final uri = Uri.tryParse(attachment.url);
			if (uri == null || uri.host.isEmpty || uri.pathSegments.isEmpty) {
				return;
			}
			final isPlaylist = uri.path.endsWith('.m3u8');

			// The old downloader used the same path for partial and complete files.
			// An m3u8 alone is useless offline. Look for its converted MP4 below.
			if (downloadDirectories.isNotEmpty && !isPlaylist && attachment.sizeInBytes != null) {
				final digest = base64Url.encode(md5.convert(utf8.encode(attachment.url)).bytes);
				for (final directory in downloadDirectories) {
					final file = directory.file(digest);
					if ((await file.stat()).size == attachment.sizeInBytes) {
						await moveToAttachmentCache(AttachmentCache.target(imageboardKey, attachment), file);
						break;
					}
				}
			}

			if (!migrateConversions || (!isPlaylist && attachment.type != AttachmentType.webm)) {
				return;
			}
			final file = MediaConversion.toMp4(uri).getDestination(directory: legacyConversionDirectory);
			if (!p.isWithin(legacyConversionDirectory.path, file.path) || !await file.exists()) {
				return;
			}
			final conversionTarget = AttachmentCache.target(imageboardKey, attachment, AttachmentRepresentation.convertedMp4);
			// The old filename could also refer to a different query or audio source.
			if (uri.hasQuery || attachment.soundSource != null ||
					(conversionTargetsByPath.containsKey(file.path) && conversionTargetsByPath[file.path] != conversionTarget)) {
				conversionTargetsByPath[file.path] = null;
			}
			else {
				conversionTargetsByPath[file.path] = conversionTarget;
			}
		}

		for (final state in sharedThreadStateBox.values.toList()) {
			final thread = await state.getThread();
			if (thread == null) {
				continue;
			}
			for (final attachment in {
				...thread.attachments,
				...thread.posts_.expand((post) => post.attachments)
			}) {
				await migrateAttachment(state.imageboardKey, attachment);
			}
		}
		for (final site in settings.savedPostsBySite.entries) {
			for (final saved in site.value.values.toList()) {
				for (final attachment in saved.post.attachments) {
					await migrateAttachment(site.key, attachment);
				}
			}
		}
		for (final entry in conversionTargetsByPath.entries) {
			if (entry.value case final conversionTarget?) {
				await moveToAttachmentCache(conversionTarget, File(entry.key));
			}
		}
		for (final directory in downloadDirectories) {
			if (p.isWithin(temp.path, directory.path)) {
				await directory.delete(recursive: true);
			}
		}
		if (migrateImages) {
			// Keep thumbnails and other network images under their existing keys.
			await legacyImages.rename(temp.dir(_imagesDir).path);
		}
		if (migrateConversions) {
			await legacyConversionDirectory.rename(conversionCacheDirectory.path);
		}
	}

	static Future<void> initializeAttachmentCache() async {
		await MediaScan.initializeStatic();
		try {
			await _migrateLegacyAttachmentCache();
		}
		catch (e, st) {
			print('Attachment cache import failed: $e\n$st');
		}
		await AttachmentCache.initialize();
	}

	static Future<void> _trimFilesystemCaches(Set<String> retainedThreadKeys, Duration? olderThan) async {
		await AttachmentCache.trim(retainedThreadKeys: retainedThreadKeys);
		if (olderThan != null) {
			await clearFilesystemCaches(olderThan);
		}
		await MediaScan.pruneFileScans();
	}

	static Future<void> clearFilesystemCaches(Duration? olderThan) async {
		try {
			DateTime? deadline;
			if (olderThan != null) {
				deadline = DateTime.now().subtract(olderThan);
			}
			int deletedSize = 0;
			int deletedCount = 0;
			final directories = <Directory>[];
			// Delete all also covers files outside the current thread layout.
			await for (final child in _clearableCacheRoots(includeAttachments: deadline == null).asyncExpand((root) async* {
				if (root is Directory) {
					if (deadline == null && root.path != AttachmentCache.temporary.path) {
						directories.add(root);
					}
					yield* root.list(recursive: true, followLinks: false);
				}
				else {
					yield root;
				}
			}).handleError(
				(e) => print('Ignoring list error $e'),
				test: (e) => e is FileSystemException
			)) {
				if (child is Link) {
					continue;
				}
				final stat = await child.stat();
				if (stat.type == FileSystemEntityType.file) {
					// Probably something from file_pickers
					if ((deadline == null || stat.accessed.compareTo(deadline) < 0)) {
						deletedSize += stat.size;
						deletedCount++;
						try {
							await child.delete();
						}
						catch (e) {
							print('Error deleting file: $e');
						}
					}
				}
				else if (child is Directory && (deadline == null || stat.accessed.isBefore(deadline))) {
					directories.add(child);
				}
			}
			// Recursive listings visit parents first. Only delete directories left empty
			// after removing the expired files and their subdirectories.
			for (final dir in directories.reversed) {
				try {
					if (await dir.list(followLinks: false).isEmpty) {
						await dir.delete();
					}
				}
				on PathNotFoundException {
					// Already removed.
				}
				on FileSystemException catch (e) {
					print('Error deleting directory: $e');
				}
			}
			if (deadline == null) {
				AttachmentCache.onTemporaryCacheCleared();
				await MediaScan.pruneFileScans();
			}
			if (isDesktop()) {
				return;
			}
			final oldSavedThumbnailsDir = documentsDirectory.dir('saved_attachments_thumbs');
			if ((await oldSavedThumbnailsDir.stat()).type == FileSystemEntityType.directory) {
				// No longer needed, thumbnails handled via MediaConversion from full file
				try {
					await oldSavedThumbnailsDir.delete(recursive: true);
				}
				catch (e, st) {
					Future.error(e, st); // crashlytics
				}
			}
			if (Platform.isIOS) {
				// FlutterEXIFRotation left various discarded JPEGs in the documentsDirectory
				await for (final child in documentsDirectory.list().handleError(
					(e) => print('Ignoring list error $e'),
					test: (e) => e is FileSystemException
				)) {
					if (!child.path.endsWith('.jpg') && !child.path.endsWith('.jpeg')) {
						continue;
					}
					final stat = await child.stat();
					if (stat.type == FileSystemEntityType.file) {
						try {
							await child.delete();
						}
						on FileSystemException catch (e) {
							print('Failed to delete junk JPEG ${child.path}: $e');
						}
					}
				}
			}
			if (deletedCount > 0) {
				print('Deleted $deletedCount files totalling ${(deletedSize / kMB).toStringAsFixed(1)} MB');
			}
			if ((await FilePicker.platform.clearTemporaryFiles()) ?? false) {
				print('Deleted FilePicker junk');
			}
		}
		finally {
			ensureTemporaryDirectoriesExist();
			// Needs to recreate its file
			await LoggingInterceptor.instance.initialize();
		}
	}

	static Future<void> cleanupThreads(Iterable<Imageboard> imageboards) async {
		final openThreads = tabs.tryMap((tab) => tab.threadStateBoxKey).toSet();
		Duration? olderThan;
		if (settings.automaticCacheClearDays < 100000) {
			olderThan = Duration(days: settings.automaticCacheClearDays);
			final deadline = DateTime.now().subtract(olderThan);
			final toPreserve = {...openThreads};
			for (final imageboard in imageboards) {
				toPreserve.addAll(imageboard.persistence.savedPosts.values.map((v) => getThreadStateBoxKey(imageboard.key, v.post.threadIdentifier)));
				toPreserve.addAll(imageboard.persistence.browserState.threadWatches.keys.map((v) => getThreadStateBoxKey(imageboard.key, v)));
			}
			final toDelete = sharedThreadStateBox.mapEntries.where((entry) {
				final ts = entry.value;
				return !ts.keepMediaOffline && ts.youIds.isEmpty // no replies
					&& ts.lastOpenedTime.isBefore(deadline) // not opened recently
					&& ts.savedTime == null // not saved
					&& !toPreserve.contains(entry.key); // open tab, saved post or thread watch
			}).map((e) => e.key).toList();
			if (toDelete.isNotEmpty) {
				print('Deleting ${toDelete.length} thread states');
				await sharedThreadStateBox.deleteAll(toDelete);
			}
		}

		final retainedThreadKeys = sharedThreadStateBox.keys.cast<String>().toSet()..addAll(openThreads);
		unawaited(_trimFilesystemCaches(retainedThreadKeys, olderThan));
		final cachedThreadKeys = sharedThreadsBox.keys.toSet();
		cachedThreadKeys.removeAll(retainedThreadKeys);
		if (cachedThreadKeys.isNotEmpty) {
			print('Deleting ${cachedThreadKeys.length} cached threads');
			await sharedThreadsBox.deleteAll(cachedThreadKeys);
		}
		if (spanCacheDirectory.existsSync()) {
			final spanCacheDirPathLen = spanCacheDirectory.path.length;
			for (final file in spanCacheDirectory.listSync(recursive: true)) {
				if (file.statSync().type == FileSystemEntityType.file && file.path.endsWith('.bin')) {
					// After spancache/, before .bin
					final key = file.path.substring(spanCacheDirPathLen + 1, file.path.length - 4);
					if (!retainedThreadKeys.contains(key)) {
						print('Deleting $key cached spans');
						file.deleteSync();
					}
				}
			}
		}
	}

	Future<void> deleteAllData() async {
		settings.savedPostsBySite.remove(imageboardKey);
		settings.browserStateBySite.remove(imageboardKey);
		for (final ts in sharedThreadStateBox.values.toList()) {
			if (ts.imageboardKey == imageboardKey) {
				await ts.delete();
			}
		}
	}

	String get _deprecatedThreadStatesBoxName => '${_boxPrefix}threadStates_$imageboardKey';
	String get _deprecatedThreadStatesBackupBoxName => '${_backupBoxPrefix}threadStates_$imageboardKey';

	static bool _boxExists(String boxName) {
		return alreadyExistingBoxes.contains(boxName.toLowerCase());
	}

	Future<void> initialize() async {
		if (_boxExists(_deprecatedThreadStatesBoxName)) {
			Box<PersistentThreadState>? deprecatedThreadStatesBox;
			try {
				deprecatedThreadStatesBox = await Hive.openBox(_deprecatedThreadStatesBoxName);
			}
			catch (e, st) {
				if (_boxExists(_deprecatedThreadStatesBackupBoxName)) {
					try {
						deprecatedThreadStatesBox = await Hive.openBox(_deprecatedThreadStatesBackupBoxName);
					}
					catch (e, st) {
						Future.error(e, st);
					}
				}
				else {
					Future.error(e, st);
				}
			}
			if (deprecatedThreadStatesBox != null) {
				for (final key in deprecatedThreadStatesBox.keys) {
					if (sharedThreadStateBox.containsKey('imageboardKey/$key')) {
						continue;
					}
					final ts = deprecatedThreadStatesBox.get(key)!;
					final newTs = PersistentThreadState(
						imageboardKey: imageboardKey,
						board: ts.board,
						id: ts.id,
						showInHistory: true
					);
					newTs.lastSeenPostId = ts.lastSeenPostId;
					newTs.lastOpenedTime = ts.lastOpenedTime;
					newTs.savedTime = ts.savedTime;
					newTs.receipts = ts.receipts;
					//newTs._thread = ts._thread;
					newTs.board = ts._deprecatedThread?.board ?? '';
					newTs.id = ts._deprecatedThread?.id ?? 0;
					setCachedThread(imageboardKey, newTs.board, newTs.id, ts._deprecatedThread);
					newTs.postsMarkedAsYou = ts.postsMarkedAsYou;
					newTs.hiddenPostIds = ts.hiddenPostIds;
					newTs.deprecatedDraftReply = ts.deprecatedDraftReply;
					newTs.treeHiddenPostIds = ts.treeHiddenPostIds;
					newTs.hiddenPosterIds = ts.hiddenPosterIds;
					newTs.translatedPosts = ts.translatedPosts;
					newTs.autoTranslate = ts.autoTranslate;
					newTs.useTree = ts.useTree;
					newTs.variant = ts.variant;
					newTs.collapsedItems = ts.collapsedItems;
					newTs.downloadedAttachmentIds = ts.downloadedAttachmentIds;
					sharedThreadStateBox.put('$imageboardKey/$key', newTs);
				}
				await deprecatedThreadStatesBox.close();
				if (_boxExists(_deprecatedThreadStatesBoxName)) {
					await Hive.deleteBoxFromDisk(_deprecatedThreadStatesBoxName);
				}
				if (_boxExists(_deprecatedThreadStatesBackupBoxName)) {
					await Hive.deleteBoxFromDisk(_deprecatedThreadStatesBackupBoxName);
				}
			}
		}
		if (_boxExists('searches_$imageboardKey')) {
			print('Migrating searches box');
			final searchesBox = await Hive.openBox<PersistentRecentSearches>('${_boxPrefix}searches_$imageboardKey');
			final existingRecentSearches = searchesBox.get('recentSearches');
			if (existingRecentSearches != null) {
				settings.deprecatedRecentSearchesBySite[imageboardKey] = existingRecentSearches;
			}
			await searchesBox.deleteFromDisk();
		}
		if (settings.deprecatedRecentSearchesBySite[imageboardKey]?.entries.isNotEmpty == true) {
			print('Migrating recent searches');
			for (final search in settings.deprecatedRecentSearchesBySite[imageboardKey]!.entries) {
				Persistence.recentSearches.add(search..imageboardKey = imageboardKey);
			}
		}
		settings.deprecatedRecentSearchesBySite.remove(imageboardKey);
		if (_boxExists('browserStates_$imageboardKey')) {
			print('Migrating browser states box');
			final browserStateBox = await Hive.openBox<PersistentBrowserState>('${_boxPrefix}browserStates_$imageboardKey');
			final existingBrowserState = browserStateBox.get('browserState');
			if (existingBrowserState != null) {
				settings.browserStateBySite[imageboardKey] = existingBrowserState;
			}
			await browserStateBox.deleteFromDisk();
		}
		settings.browserStateBySite.putIfAbsent(imageboardKey, () => PersistentBrowserState(
			hiddenIds: {},
			favouriteBoards: [],
			autosavedIds: {},
			autowatchedIds: {},
			deprecatedHiddenImageMD5s: {},
			loginFields: {},
			threadWatches: {},
			boardWatches: [],
			notificationsMigrated: true,
			deprecatedBoardSortingMethods: {},
			deprecatedBoardReverseSortings: {},
			catalogVariants: {},
			postingNames: {},
			useCatalogGridPerBoard: {},
			overrideShowIds: {},
			outbox: [],
			disabledArchiveNames: {},
			postSortingMethodPerBoard: {},
			downloadSubfoldersPerBoard: {},
			postingFlags: {},
			filesPerPostMigrated: true
		));
		if (browserState.deprecatedTabs.isNotEmpty && ImageboardRegistry.instance.getImageboardUnsafe(imageboardKey) != null) {
			print('Migrating tabs');
			for (final deprecatedTab in browserState.deprecatedTabs) {
				if (Persistence.tabs.length == 1 && Persistence.tabs.first.imageboardKey == null) {
					// It's the dummy tab
					Persistence.tabs.clear();
				}
				Persistence.tabs.add(deprecatedTab..imageboardKey = imageboardKey);
			}
			browserState.deprecatedTabs.clear();
			didUpdateBrowserState();
		}
		if (_boxExists('boards_$imageboardKey')) {
			print('Migrating from site-specific boards box');
			final boardBox = await Hive.openBox<ImageboardBoard>('${_boxPrefix}boards_$imageboardKey');
			settings.deprecatedBoardsBySite[imageboardKey] = {
				for (final key in boardBox.keys) key.toString(): boardBox.get(key)!
			};
			await boardBox.deleteFromDisk();
		}
		if (settings.deprecatedBoardsBySite.containsKey(imageboardKey)) {
			print('Migrating to shared boards box');
			for (final board in settings.deprecatedBoardsBySite[imageboardKey]!.values) {
				sharedBoardsBox.put('$imageboardKey/${board.name.toLowerCase()}', board);
			}
			settings.deprecatedBoardsBySite.remove(imageboardKey);
		}
		if (_boxExists('savedAttachments_$imageboardKey')) {
			print('Migrating saved attachments box');
			final savedAttachmentsBox = await Hive.openBox<SavedAttachment>('${_boxPrefix}savedAttachments_$imageboardKey');
			settings.savedAttachmentsBySite[imageboardKey] = {
				for (final key in savedAttachmentsBox.keys) key.toString(): savedAttachmentsBox.get(key)!
			};
			await savedAttachmentsBox.deleteFromDisk();
		}
		settings.savedAttachmentsBySite.putIfAbsent(imageboardKey, () => {});
		if (_boxExists('savedPosts_$imageboardKey')) {
			print('Migrating saved posts box');
			final savedPostsBox = await Hive.openBox<SavedPost>('${_boxPrefix}savedPosts_$imageboardKey');
			settings.savedPostsBySite[imageboardKey] = {
				for (final key in savedPostsBox.keys) key.toString(): savedPostsBox.get(key)!
			};
			await savedPostsBox.deleteFromDisk();
		}
		settings.savedPostsBySite.putIfAbsent(imageboardKey, () => {});
		// Cleanup expanding lists
		for (final list in browserState.autosavedIds.values) {
			list.removeRange(0, max(0, list.length - _maxAutosavedIdsPerBoard));
		}
		for (final list in browserState.autowatchedIds.values) {
			list.removeRange(0, max(0, list.length - _maxAutosavedIdsPerBoard));
		}
		for (final list in browserState.hiddenIds.values) {
			list.removeRange(0, max(0, list.length - _maxHiddenIdsPerBoard));
		}
		for (final list in browserState.overrideShowIds.values) {
			list.removeRange(0, max(0, list.length - _maxHiddenIdsPerBoard));
		}
		if (!browserState.notificationsMigrated) {
			browserState.threadWatches.clear();
			for (final threadState in sharedThreadStateBox.values) {
				if (threadState.imageboardKey == imageboardKey && threadState.savedTime != null && threadState.thread?.isArchived == false) {
					browserState.threadWatches[threadState.identifier] ??= ThreadWatch(
						board: threadState.board,
						threadId: threadState.id,
						youIds: threadState.youIds.toList()..sort(),
						localYousOnly: true,
						pushYousOnly: true,
						lastSeenId: threadState.thread?.posts_.last.id ?? threadState.id,
						watchTime: DateTime.now(),
						notifyOnSecondLastPage: false,
						notifyOnLastPage: true,
						notifyOnDead: false
					);
				}
			}
			browserState.notificationsMigrated = true;
		}
		for (final savedPost in savedPosts.values) {
			if (savedPost.deprecatedThread != null) {
				print('Migrating saved ${savedPost.post} to ${savedPost.post.threadIdentifier}');
				getThreadState(savedPost.post.threadIdentifier).thread ??= savedPost.deprecatedThread;
				savedPost.deprecatedThread = null;
			}
		}
		for (final threadWatch in browserState.deprecatedThreadWatches) {
			browserState.threadWatches[threadWatch.threadIdentifier] ??= threadWatch;
		}
		browserState.deprecatedThreadWatches = []; // Can't use .clear(), it could be const
		for (final savedAttachment in savedAttachments.values) {
			if (savedAttachment.savedExt == null) {
				if (savedAttachment.attachment.ext == '.webm') {
					// It might be WEBM saved with .mp4 extension
					try {
						final fileBefore = savedAttachment.file;
						final scan = await MediaScan.scan(fileBefore.uri);
						savedAttachment.savedExt = (scan.codec == 'h264') ? '.mp4' : '.webm';
						final fileAfter = savedAttachment.file;
						if (fileBefore.path != fileAfter.path) {
							await fileBefore.rename(fileAfter.path);
						}
					}
					catch (e, st) {
						Future.error(e, st); // Report to crashlytics
					}
				}
				else {
					savedAttachment.savedExt = savedAttachment.attachment.ext;
				}
			}
		}
		if (settings.homeImageboardKey == imageboardKey) {
			tabs.first.board = maybeGetBoard(settings.homeBoardName)?.name;
			// Open at catalog, but keep previous thread available in pull tab
			tabs.first.threadForPullTab = tabs.first.thread;
			tabs.first.thread = null;
			// Clear catalog search
			tabs.first.initialSearch = null;
		}
		if (_threadIdToBumpInHistory?.$1 == imageboardKey) {
			// The previous thread in the home tab was replaced by the board switcher
			// Make sure it appears at the top of the history
			final threadToBump = _threadIdToBumpInHistory?.$2;
			if (threadToBump != null) {
				getThreadStateIfExists(threadToBump)?..lastOpenedTime = DateTime.now()..save();
			}
		}
		for (final threadState in sharedThreadStateBox.values) {
			if (threadState.imageboardKey != imageboardKey) {
				continue;
			}
			final reply = threadState.deprecatedDraftReply;
			final options = threadState.deprecatedReplyOptions;
			if ((reply?.isNotEmpty ?? false) || (options?.isNotEmpty ?? false)) {
				threadState.draft = DraftPost(
					board: threadState.board,
					threadId: threadState.id,
					name: null,
					files: [],
					options: options,
					text: reply ?? '',
					useLoginSystem: null
				);
				threadState.deprecatedDraftReply = null;
				threadState.deprecatedReplyOptions = null;
			}
		}
		settings.save();
	}

	PersistentThreadState? getThreadStateIfExists(ThreadIdentifier? thread) {
		if (thread == null) {
			return null;
		}
		return sharedThreadStateBox.get(getThreadStateBoxKey(imageboardKey, thread));
	}

	PersistentThreadState getThreadState(ThreadIdentifier thread, {bool updateOpenedTime = false, bool initiallyHideFromHistory = false}) {
		final existingState = sharedThreadStateBox.get(getThreadStateBoxKey(imageboardKey, thread));
		if (existingState != null) {
			if (updateOpenedTime) {
				existingState.lastOpenedTime = DateTime.now();
				existingState.showInHistory ??= Persistence.settings.recordThreadsInHistory;
				existingState.save();
			}
			return existingState;
		}
		final newState = PersistentThreadState(
			imageboardKey: imageboardKey,
			board: thread.board,
			id: thread.id,
			showInHistory: initiallyHideFromHistory ? null : Persistence.settings.recordThreadsInHistory
		);
		sharedThreadStateBox.put(getThreadStateBoxKey(imageboardKey, thread), newState);
		return newState;
	}

	ImageboardBoard? maybeGetBoard(String boardName) => sharedBoardsBox.get('$imageboardKey/${boardName.toLowerCase()}');

	ImageboardBoard getBoard(String boardName) {
		final board = maybeGetBoard(boardName);
		if (board != null) {
			return board;
		}
		else {
			return ImageboardBoard(
				title: boardName,
				name: boardName,
				webmAudioAllowed: false,
				isWorksafe: true,
				maxWebmDurationSeconds: 120,
				maxImageSizeBytes: 4000000,
				maxWebmSizeBytes: 4000000,
				filesPerPost: 1
			);
		}
	}

	Iterable<ImageboardBoard> get boards => sharedBoardsBox.keys.where((k) {
		final str = (k as String);
		return str.length > (imageboardKey.length + 1)
			&& str[imageboardKey.length] == '/'
			&& str.startsWith(imageboardKey);
	}).map((k) => sharedBoardsBox.get(k)!);

	Future<void> setBoard(String boardName, ImageboardBoard board) async{
		await sharedBoardsBox.put('$imageboardKey/${boardName.toLowerCase()}', board);
	}

	Future<void> removeBoard(String boardName) async{
		await sharedBoardsBox.delete('$imageboardKey/${boardName.toLowerCase()}');
	}

	SavedAttachment? getSavedAttachment(Attachment attachment) {
		return savedAttachments[attachment.globalId];
	}

	Future<void> saveAttachment(Attachment attachment, File fullResolutionFile, String ext) async {
		final newSavedAttachment = SavedAttachment(
			attachment: attachment,
			savedTime: DateTime.now(),
			savedExt: ext
		);
		await AttachmentCache.storeSavedFile(newSavedAttachment, fullResolutionFile);
		savedAttachments[attachment.globalId] = newSavedAttachment;
		await settings.save();
		savedAttachmentsListenable.didUpdate();
		if (savedAttachments.length == 1) {
			attachmentSourceNotifier.didUpdate();
		}
	}

	void deleteSavedAttachment(Attachment attachment) {
		savedAttachments.remove(attachment.globalId);
		// Don't actually delete file, in case the user resaves it quickly.
		if (savedAttachments.isEmpty) {
			attachmentSourceNotifier.didUpdate();
		}
		settings.save();
		savedAttachmentsListenable.didUpdate();
	}

	SavedPost? getSavedPost(Post post) {
		return savedPosts[post.globalId];
	}

	void savePost(Post post, {DateTime? savedTime}) {
		savedPosts[post.globalId] = SavedPost(post: post, savedTime: savedTime ?? DateTime.now());
		settings.save();
		// Likely will force the widget to rebuild
		getThreadState(post.threadIdentifier).save();
		savedPostsListenable.didUpdate();
	}

	void unsavePost(Post post) {
		savedPosts.remove(post.globalId);
		settings.save();
		// Likely will force the widget to rebuild
		getThreadStateIfExists(post.threadIdentifier)?.save();
		savedPostsListenable.didUpdate();
	}

	static String getThreadStateBoxKey(String imageboardKey, ThreadIdentifier thread) => '$imageboardKey/${thread.board.toLowerCase()}/${thread.id}';

	ValueListenable<PersistentThreadState?> listenForPersistentThreadStateChanges(ThreadIdentifier thread) {
		return BoxAndObjectListenable(sharedThreadStateBox, getThreadStateBoxKey(imageboardKey, thread));
	}

	Future<void> storeBoards(List<ImageboardBoard> newBoards) async {
		final deadline = lastAppUseTime.subtract(const Duration(days: 14));
		for (final k in sharedBoardsBox.keys) {
			if (k is! String || !k.startsWith('$imageboardKey/')) {
				continue;
			}
			final v = sharedBoardsBox.get(k)!;
			if ((v.additionalDataTime == null || v.additionalDataTime!.isBefore(deadline)) && !browserState.favouriteBoards.contains(v.boardKey)) {
				sharedBoardsBox.delete(k);
			}
		}
		for (final newBoard in newBoards) {
			final key = '$imageboardKey/${newBoard.name.toLowerCase()}';
			final old = sharedBoardsBox.get(key);
			if (old?.additionalDataTime == null || (old?.popularity != newBoard.popularity) || (old?.filesPerPost != newBoard.filesPerPost)) {
				sharedBoardsBox.put(key, newBoard);
			}
		}
	}

	static Future<void> saveTabs() async {
		await settings.save();
	}
	Future<void> didUpdateBrowserState() async {
		settings.save();
		notifyListeners();
	}

	static Future<void> didUpdateRecentSearches() async {
		settings.save();
		recentSearchesListenable.didUpdate();
	}

	Future<void> didUpdateSavedPost() async {
		settings.save();
		savedPostsListenable.didUpdate();
	}

	static List<String> get recentWebImageSearches => settings.recentWebImageSearches;
	static Future<void> handleWebImageSearch(String query) async {
		if (recentWebImageSearches.contains(query)) {
			// Bump
			settings.recentWebImageSearches = [query, ...recentWebImageSearches.where((e) => e != query)];
		}
		else {
			settings.recentWebImageSearches = [query, ...recentWebImageSearches.take(_maxRecentItems)];
		}
		await settings.save();
	}
	static Future<void> removeRecentWebImageSearch(String query) async {
		recentWebImageSearches.remove(query);
		await settings.save();
	}

	static Future<void> clearCookies({required bool? fromWifi}) async {
		final icon = switch (fromWifi ?? Settings.instance.isConnectedToWifiForCookies) {
			true => CupertinoIcons.wifi,
			false => CupertinoIcons.antenna_radiowaves_left_right
		};
		try {
			await webview.CookieManager.instance().deleteAllCookies();
			final jar = switch (fromWifi) {
				true => Persistence.wifiCookies,
				null => Persistence.currentCookies,
				false => Persistence.cellularCookies
			};
			await jar.deleteAll();
			for (final imageboard in ImageboardRegistry.instance.imageboardsIncludingDev) {
				imageboard.site.didClearCookies(jar);
			}
			showToast(
				context: ImageboardRegistry.instance.context!,
				icon: icon,
				message: 'Cleared cookies'
			);
		}
		on PathNotFoundException {
			showToast(
				context: ImageboardRegistry.instance.context!,
				icon: icon,
				message: 'Cookies already cleared'
			);
		}
	}

	static Future<List<webview.Cookie>> saveCookiesFromWebView(Uri uri) async {
		final cookies = await webview.CookieManager.instance().getCookies(url: webview.WebUri.uri(uri));
		await currentCookies.saveFromResponse(uri, cookies.map((cookie) {
			final newCookie = MyCookie(cookie.name, cookie.value as String);
			newCookie.domain = normalizeWebViewCookieDomain(
				cookie.domain,
				leadingDotIndicatesDomainCookie: Platform.isIOS || Platform.isMacOS
			);
			if (cookie.expiresDate != null) {
				newCookie.expires = DateTime.fromMillisecondsSinceEpoch(cookie.expiresDate!);
			}
			newCookie.httpOnly = cookie.isHttpOnly ?? false;
			newCookie.path = cookie.path;
			newCookie.secure = cookie.isSecure ?? false;
			return newCookie;
		}).toList());
		return cookies;
	}

	SpamFilterStatus getSpamFilterStatus(String? ip) {
		final receipts = Persistence.sharedThreadStateBox.values.expand<PostReceipt>((state) {
			if (state.imageboardKey != imageboardKey) {
				return const Iterable.empty();
			}
			return state.receipts.where((r) => r.ip == ip);
		}).toList();
		final nullTime = DateTime(2000);
		receipts.sort((a, b) {
			return (a.time ?? nullTime).compareTo(b.time ?? nullTime);
		});
		if (receipts.length > 10) {
			// Don't look too far back
			receipts.removeRange(0, receipts.length - 10);
		}
		// Sorted so newest receipt is last
		if (receipts.isEmpty) {
			// Fresh IP
			return SpamFilterStatus.never;
		}
		else if (receipts.last.spamFiltered) {
			// Last post was spam-filtered
			return SpamFilterStatus.currently;
		}
		else if (receipts.any((r) => r.spamFiltered) && ip != null) {
			// Some previous post was spam-filtered
			return SpamFilterStatus.recently;
		}
		else {
			// Never spam-filtered
			return SpamFilterStatus.never;
		}
	}

	@override
	String toString() => 'Persistence($imageboardKey)';
}

const _maxRecentItems = 50;
@HiveType(typeId: 8)
class PersistentRecentSearches {
	@HiveField(0, merger: OrderedSetLikePrimitiveListMerger<ImageboardArchiveSearchQuery>())
	List<ImageboardArchiveSearchQuery> entries = [];

	void handleSearch(ImageboardArchiveSearchQuery entry) {
		if (entries.contains(entry)) {
			bump(entry);
		}
		else {
			add(entry);
		}
	}

	void add(ImageboardArchiveSearchQuery entry) {
		entries = [entry, ...entries.take(_maxRecentItems)];
	}

	void bump(ImageboardArchiveSearchQuery entry) {
		entries = [entry, ...entries.where((e) => e != entry)];
	}

	void remove(ImageboardArchiveSearchQuery entry) {
		entries = [...entries.where((e) => e != entry)];
	}

	PersistentRecentSearches();
}

enum PostHidingState {
	none,
	shown,
	hidden,
	treeHidden;
}

class TreePathListMerger extends FieldMerger<List<List<int>>> {
	const TreePathListMerger();

	@override
  bool merge(
    MergerController<List<List<int>>> merger,
    List<List<int>> yours,
    List<List<int>> theirs,
    List<List<int>>? base
  ) {
		if (yours.length == theirs.length) {
			// Fast path
			bool ok = true;
			for (int i = 0; ok && i < yours.length; i++) {
				final your = yours[i];
				final their = theirs[i];
				if (your.length == their.length) {
					ok = false;
					break;
				}
				for (int j = 0; j < your.length; j++) {
					if (your[j] != their[j]) {
						ok = false;
						break;
					}
				}
			}
			if (ok) {
				// Complete match
				return true;
			}
		}
		final bothString = <String>{};
		for (final your in yours) {
			bothString.add(your.join(','));
		}
		for (final their in theirs) {
			bothString.add(their.join(','));
		}
		final both = bothString.map((x) => x.split(',').map(int.parse).toList(growable: false));
		yours.clear();
		yours.addAll(both);
		theirs.clear();
		theirs.addAll(both);
		return true;
	}
}

// These are positional batches, so merging lists by union would change their
// meaning. Merge the whole list, comparing the contents of the efficient sets.
class TreeBatchOverridesMerger extends FieldMerger<List<EfficientlyStoredIntSet>> {
	const TreeBatchOverridesMerger();

	@override
	bool merge(MergerController<List<EfficientlyStoredIntSet>> merger,
			List<EfficientlyStoredIntSet> yours, List<EfficientlyStoredIntSet> theirs,
			List<EfficientlyStoredIntSet>? base) {
		if (treeBatchOverridesEqual(yours.map((batch) => batch.data), theirs.map((batch) => batch.data))) {
			return true;
		}
		if (!merger.canWrite) return false;
		if (base != null && treeBatchOverridesEqual(theirs.map((batch) => batch.data), base.map((batch) => batch.data))) {
			merger.writeTheirs([for (final batch in yours) EfficientlyStoredIntSet(batch.data.toSet())]);
		}
		else if (base != null && treeBatchOverridesEqual(yours.map((batch) => batch.data), base.map((batch) => batch.data))) {
			merger.writeYours([for (final batch in theirs) EfficientlyStoredIntSet(batch.data.toSet())]);
		}
		else {
			merger.reportSelfConflict();
		}
		return true;
	}
}

void _readHookPersistentThreadStateFields(List<dynamic> fields) {
	// Migrate the single boundary between old and new replies.
	fields[PersistentThreadStateFields.kTreeBatchBoundaries] ??= <int>[];
	if (fields[PersistentThreadStateFields.kTreeBatchBoundaries] case final int boundary) {
		fields[PersistentThreadStateFields.kTreeBatchBoundaries] = <int>[boundary];
	}
	final boundaryCount = (fields[PersistentThreadStateFields.kTreeBatchBoundaries] as List).length;
	fields[PersistentThreadStateFields.kTreeBatchOverrides] ??= <EfficientlyStoredIntSet>[];
	// First convert the shipped single set to the unshipped list format.
	if (fields[PersistentThreadStateFields.kTreeBatchOverrides] case final EfficientlyStoredIntSet legacyOverrides) {
		fields[PersistentThreadStateFields.kTreeBatchOverrides] = <EfficientlyStoredIntSet>[
			legacyOverrides
		];
	}
	if (fields[PersistentThreadStateFields.kTreeBatchOverrides] case final List batches when batches.length <= boundaryCount) {
		// Unshipped lists omitted batch 0. New lists always include
		// all batches, including the open one, so their lengths distinguish them.
		fields[PersistentThreadStateFields.kTreeBatchOverrides] = <EfficientlyStoredIntSet>[
			EfficientlyStoredIntSet({}),
			...batches.cast<EfficientlyStoredIntSet>(),
			for (int i = batches.length; i < boundaryCount; i++) EfficientlyStoredIntSet({})
		];
	}
}

@HiveType(typeId: 3, readHook: _readHookPersistentThreadStateFields)

class PersistentThreadState extends EasyListenable with HiveObjectMixin implements Filterable, ValueListenable<PersistentThreadState> {
	@HiveField(0)
	int? lastSeenPostId;
	@HiveField(1)
	DateTime lastOpenedTime;
	@HiveField(6)
	DateTime? savedTime;
	@HiveField(3, merger: MapLikeListMerger<PostReceipt, int>(
		childMerger: AdaptedMerger(PostReceiptAdapter.kTypeId),
		keyer: PostReceiptFields.getId
	))
	List<PostReceipt> receipts = [];
	@HiveField(4)
	Thread? _deprecatedThread;
	@HiveField(5)
	bool deprecatedUseArchive = false;
	@HiveField(7, defaultValue: <int>[], merger: SetLikePrimitiveListMerger<int>())
	List<int> postsMarkedAsYou = [];
	@HiveField(8, defaultValue: <int>[], merger: SetLikePrimitiveListMerger<int>())
	List<int> hiddenPostIds = [];
	@HiveField(9)
	String? deprecatedDraftReply;
	@HiveField(10, defaultValue: <int>[], merger: SetLikePrimitiveListMerger<int>())
	List<int> treeHiddenPostIds = [];
	@HiveField(11, defaultValue: <String>[], merger: SetLikePrimitiveListMerger<String>())
	List<String> hiddenPosterIds = [];
	@HiveField(12, defaultValue: <int, Post>{})
	Map<int, Post> translatedPosts = {};
	@HiveField(13, defaultValue: false)
	bool autoTranslate = false;
	@HiveField(14)
	bool? useTree;
	@HiveField(15)
	ThreadVariant? variant;
	@HiveField(16, defaultValue: <List<int>>[], merger: TreePathListMerger())
	List<List<int>> collapsedItems = [];
	@HiveField(17, defaultValue: <String>[], merger: SetLikePrimitiveListMerger<String>())
	List<String> downloadedAttachmentIds = [];
	@HiveField(18, defaultValue: '')
	String imageboardKey;
	// Don't persist this
	Thread? _thread;
	@HiveField(21, defaultValue: <int, int>{})
	Map<int, int> primarySubtreeParents = {};
	@HiveField(22, defaultValue: true)
	bool? showInHistory;
	/// To track scroll position
	@HiveField(23)
	int? firstVisiblePostId;
	@HiveField(24)
	final EfficientlyStoredIntSet unseenPostIds;
	@HiveField(25)
	double? firstVisiblePostAlignment;
	@HiveField(26)
	PostSortingMethod? postSortingMethod;
	@HiveField(27)
	final EfficientlyStoredIntSet postIdsToStartRepliesAtBottom;
	@HiveField(28, defaultValue: <int>[], merger: SetLikePrimitiveListMerger<int>())
	List<int> overrideShowPostIds = [];
	@HiveField(29)
	String? deprecatedReplyOptions;
	/// Inclusive ends of sealed arrival batches. The last entry is also the
	/// watermark separating existing posts from future arrivals: [maxPostId]
	/// means all existing posts belong to the old tree, with no internal splits.
	/// Empty means no batch has been exposed yet. Equal ends allow stub-only batches.
	@HiveField(30, defaultValue: <int>[], merger: ListEqualsMerger<int>())
	List<int> treeBatchBoundaries = [];
	@HiveField(31)
	DraftPost? draft;
	@HiveField(32)
	String? translatedTitle;
	/// Destination overrides: element i assigns IDs to batch i, including batch 0.
	/// Always has treeBatchBoundaries.length + 1 sets, including empty ones.
	@HiveField(33, merger: TreeBatchOverridesMerger())
	List<EfficientlyStoredIntSet> treeBatchOverrides;
	@HiveField(34, defaultValue: false)
	bool keepMediaOffline = false;

	Imageboard? get imageboard => ImageboardRegistry.instance.getImageboard(imageboardKey);

	// Don't persist this
	final bool incognito;

	PersistentThreadState({
		required this.imageboardKey,
		required this.board,
		required this.id,
		required this.showInHistory,
		this.incognito = false,
		EfficientlyStoredIntSet? unseenPostIds,
		this.postSortingMethod,
		EfficientlyStoredIntSet? postIdsToStartRepliesAtBottom,
		this.draft,
		List<EfficientlyStoredIntSet>? treeBatchOverrides
	}) : lastOpenedTime = DateTime.now(),
	     unseenPostIds = unseenPostIds ?? EfficientlyStoredIntSet({}),
			 postIdsToStartRepliesAtBottom = postIdsToStartRepliesAtBottom ?? EfficientlyStoredIntSet({}),
			 treeBatchOverrides = treeBatchOverrides == null || treeBatchOverrides.isEmpty
				? [EfficientlyStoredIntSet({})]
				: treeBatchOverrides {
		Settings.instance.filterListenable.addListener(_onGlobalFilterUpdate);
	}

	/// Record a late-loaded body once, whether its previous state was a stub or
	/// entirely missing. The arriving batch stays open until exposed in the list.
	bool recordTreeLateArrival(int postId) {
		if (treeBatchBoundaries.isEmpty || postId > treeBatchBoundaries.last ||
				treeBatchOverrides.any((batch) => batch.data.contains(postId))) {
			return false;
		}
		return treeBatchOverrides[treeBatchBoundaries.length].data.add(postId);
	}

	@override
	void dispose() {
		super.dispose();
		Settings.instance.filterListenable.removeListener(_onGlobalFilterUpdate);
	}

	void _onGlobalFilterUpdate() {
		metaFilter = _makeMetaFilter();
		_invalidate();
	}

	void _invalidate() {
		_replyIdsToYou = null;
		_filteredPosts = null;
	}

	Future<void> preinitAndWriteSpanCache(Thread thread, {bool catalog = false}) async {
		if (await thread.preinit(catalog: catalog)) {
			if (!catalog) {
				await Persistence._writeSpanCache(imageboardKey, boardKey.s, id, thread);
			}
		}
	}

	Future<Thread?> ensureThreadLoaded({bool preinit = true, bool catalog = false, bool syncIO = false}) => Persistence._ensureThreadLoadedDebouncer.debounce(this, () async {
		Thread? thread = _thread;
		if (thread != null) {
			if (preinit) {
				await preinitAndWriteSpanCache(thread, catalog: catalog);
			}
			return thread;
		}
		// This is to do preinit before setting _thread (which will generate metafilter)
		thread = await Persistence.getCachedThread(imageboardKey, board, id, syncIO: syncIO);
		if (preinit && thread != null) {
			try {
				await preinitAndWriteSpanCache(thread, catalog: catalog);
			}
			catch (e, st) {
				// The thread is corrupt or something
				Future.error(e, st); // crashlytics
				await Persistence.setCachedThread(imageboardKey, board, id, null);
				thread = null;
			}
		}
		_thread = thread;
		if (thread != null) {
			didUpdate();
			Persistence._sharedThreadStateStream.add(this);
		}
		return _thread;
	});

	Future<Thread?> getThread({bool syncIO = false}) async {
		return _thread ?? (await Persistence.getCachedThread(imageboardKey, board, id, syncIO: syncIO));
	}

	bool get isThreadCached => Persistence.isThreadCached(imageboardKey, board, id);

	Thread? get thread => _thread;
	set thread(Thread? newThread) {
		final oldThread = _thread;
		if (newThread != oldThread) {
			bool needToSave = false;
			if (oldThread != null && newThread != null) {
				final oldPosts = {
					for (final post in oldThread.posts_)
						post.id: post
				};
				for (final p in newThread.posts_) {
					if (!p.isStub && oldPosts[p.id]?.isStub != false) {
						needToSave |= recordTreeLateArrival(p.id);
						if (!youIds.contains(p.id)) {
							needToSave |= unseenPostIds.data.add(p.id);
						}
					}
					else if (oldPosts[p.id]?.edited != p.edited) {
						needToSave |= unseenPostIds.data.add(p.id);
					}
				}
			}
			else if (newThread != null && (lastSeenPostId ?? id) == id) {
				// First load
				for (final p in newThread.posts_) {
					if (!youIds.contains(p.id)) {
						needToSave |= unseenPostIds.data.add(p.id);
					}
				}
			}
			Persistence.setCachedThread(imageboardKey, board, id, newThread);
			_thread = newThread;
			// Maybe only .upvotes changed?
			if (!(oldThread?.isIdenticalForFilteringPurposes(newThread) ?? false)) {
				metaFilter = _makeMetaFilter();
				_youIds = null;
				_invalidate();
			}
			if (needToSave) {
				save();
			}
			else {
				didUpdate();
				Persistence._sharedThreadStateListenable.didUpdate();
				Persistence._sharedThreadStateStream.add(this);
			}
		}
	}

	Future<void> didMutateThread() async {
		await Persistence.setCachedThread(imageboardKey, board, id, _thread);
		metaFilter = _makeMetaFilter();
		_youIds = null;
		_invalidate();
		didUpdate();
		Persistence._sharedThreadStateListenable.didUpdate();
		Persistence._sharedThreadStateStream.add(this);
	}

	void didUpdateYourPosts() {
		_youIds = null;
		_invalidate();
	}

	Set<int> freshYouIds() {
		return receipts.where((receipt) => receipt.markAsYou).map((receipt) => receipt.id).followedBy(postsMarkedAsYou).toSet();
	}
	Set<int>? _youIds;
	Set<int> get youIds {
		_youIds ??= freshYouIds();
		return _youIds!;
	}
	Set<int>? _replyIdsToYou;
	Set<int>? replyIdsToYou() => _replyIdsToYou ??= () {
		if (youIds.isEmpty) {
			return const <int>{};
		}
		return filteredPosts()?.where((p) {
			return p.repliedToIds.any((id) => youIds.contains(id));
		}).map((p) => p.id).toSet();
	}();

	int? unseenReplyIdsToYouCount() => replyIdsToYou()?.where(unseenPostIds.data.contains).length;
	List<Post>? _filteredPosts;
	List<Post>? filteredPosts() {
		return _filteredPosts ??= _makeFilteredPosts();
	}
	bool shouldShowPost(Post p) {
		final threadResult = threadFilter.filter(imageboardKey, p);
		if (threadResult != null) {
			return !threadResult.type.hide;
		}
		final metaResult = metaFilter.filter(imageboardKey, p);
		if (metaResult != null) {
			return !metaResult.type.hide;
		}
		final globalResult = Settings.instance.globalFilter.filter(imageboardKey, p);
		if (globalResult != null) {
			return !globalResult.type.hide;
		}
		return true;
	}
	List<Post>? _makeFilteredPosts() => thread?.postsToShow.where(shouldShowPost).toList(growable: false);
	int? unseenReplyCount() {
		if (lastSeenPostId == null) {
			if (thread?.replyCount case final replyCount?) {
				return replyCount + 1;
			}
			return null;
		}
		if (unseenPostIds.data.isEmpty) {
			return 0;
		}
		return filteredPosts()?.fold<int>(0, (t, p) {
			if (!unseenPostIds.data.contains(p.id)) {
				return t;
			}
			if (p.isPageStub && p.hasOmittedReplies) {
				if (p.id == filteredPosts()?.tryLast?.parentId) {
					// Last page doesn't count if loaded
					return t;
				}
				return t + (imageboard?.site.postsPerPage ?? 1);
			}
			return t + 1;
		});
	}
	int? unseenImageCount() {
		if (lastSeenPostId == null) {
			return thread?.imageCount;
		}
		if (unseenPostIds.data.isEmpty) {
			return 0;
		}
		return filteredPosts()?.fold<int>(0, (t, p) {
			if (!unseenPostIds.data.contains(p.id)) {
				return t;
			}
			return t + p.attachments.length;
		});
	}

	@override
	String toString() => 'PersistentThreadState(key: $boxKey, lastSeenPostId: $lastSeenPostId, receipts: $receipts, lastOpenedTime: $lastOpenedTime, savedTime: $savedTime, showInHistory: $showInHistory)';

	@override
	@HiveField(19, defaultValue: '')
	String board;
	BoardKey get boardKey => ImageboardBoard.getKey(board);
	@override
	@HiveField(20, defaultValue: 0)
	int id;
	@override
	String? getFilterFieldText(String fieldName) => thread?.getFilterFieldText(fieldName);
	@override
	bool get hasFile => thread?.hasFile ?? false;
	@override
	bool get isThread => true;
	@override
	int get threadId => id;
	@override
	List<int> get repliedToIds => [];
	@override
	int get replyCount => thread?.replyCount ?? 0;
	@override
	Iterable<String> get md5s => thread?.md5s ?? [];
	@override
	bool get isDeleted => thread?.isDeleted ?? false;
	@override
	bool get isSticky => thread?.isSticky ?? false;
	@override
	DateTime get time => thread?.time ?? lastOpenedTime;

	void _maybeUpdateWatch() {
		final threadWatch = this.threadWatch;
		if (threadWatch != null) {
			imageboard?.notifications.didUpdateWatch(threadWatch, updateBrowserState: false);
		}
	}

	Filter _makeThreadFilter() => FilterCache(ThreadFilter(
		hideIds: hiddenPostIds.toSet(),
		showIds: overrideShowPostIds.toSet(),
		repliedToIds: const {},
		posterIds: hiddenPosterIds.toSet()
	));
	late Filter threadFilter = _makeThreadFilter();
	MetaFilter _makeMetaFilter() => MetaFilter(
		parent: Settings.instance.globalFilter,
		imageboardKey: imageboardKey,
		initialTreeToxicRepliedToIds: treeHiddenPostIds.toList(growable: false),
		list: thread?.posts.toList(growable: false)
	);
	late MetaFilter metaFilter = _makeMetaFilter();
	void setPostHiding(int id, PostHidingState state) {
		bool threadFilterDirty = false;
		bool metaFilterDirty = false;
		switch (state) {
			case PostHidingState.none:
				threadFilterDirty |= hiddenPostIds.remove(id);
				metaFilterDirty |= treeHiddenPostIds.remove(id);
				threadFilterDirty |= overrideShowPostIds.remove(id);
				break;
			case PostHidingState.shown:
				threadFilterDirty |= hiddenPostIds.remove(id);
				metaFilterDirty |= treeHiddenPostIds.remove(id);
				if (!overrideShowPostIds.contains(id)) {
					overrideShowPostIds.add(id);
					threadFilterDirty = true;
				}
				break;
			case PostHidingState.hidden:
				if (!hiddenPostIds.contains(id)) {
					hiddenPostIds.add(id);
					threadFilterDirty = true;
				}
				metaFilterDirty |= treeHiddenPostIds.remove(id);
				threadFilterDirty |= overrideShowPostIds.remove(id);
				break;
			case PostHidingState.treeHidden:
				if (!hiddenPostIds.contains(id)) {
					hiddenPostIds.add(id);
					threadFilterDirty = true;
				}
				if (!treeHiddenPostIds.contains(id)) {
					treeHiddenPostIds.add(id);
					metaFilterDirty = true;
				}
				threadFilterDirty |= overrideShowPostIds.remove(id);
				break;
		}
		if (threadFilterDirty) {
			threadFilter = _makeThreadFilter();
		}
		if (metaFilterDirty) {
			metaFilter = _makeMetaFilter();
		}
		if (threadFilterDirty || metaFilterDirty) {
			_invalidate();
			_maybeUpdateWatch();
		}
	}
	PostHidingState getPostHiding(int id) {
		if (treeHiddenPostIds.contains(id)) {
			return PostHidingState.treeHidden;
		}
		else if (hiddenPostIds.contains(id)) {
			return PostHidingState.hidden;
		}
		else if (overrideShowPostIds.contains(id)) {
			return PostHidingState.shown;
		}
		return PostHidingState.none;
	}

	void hidePosterId(String id) {
		hiddenPosterIds.add(id);
		// invalidate cache
		threadFilter = _makeThreadFilter();
		_invalidate();
		_maybeUpdateWatch();
	}
	void unHidePosterId(String id) {
		hiddenPosterIds.remove(id);
		// invalidate cache
		threadFilter = _makeThreadFilter();
		_invalidate();
		_maybeUpdateWatch();
	}

	bool isAttachmentDownloaded(Attachment attachment) => downloadedAttachmentIds.contains(attachment.id);

	void didDownloadAttachment(Attachment attachment) {
		downloadedAttachmentIds.add(attachment.id);
		save();
	}

	@override
	Future<void> save() async {
		if (incognito) {
			didUpdate();
		}
		else {
			await super.save();
		}
	}

	Future<void> setKeepMediaOffline(bool keepOffline) async {
		if (!keepOffline) {
			AttachmentCache.preloadFor(this)?.cancel();
		}
		await AttachmentCache.moveThreadMedia(this, keepOffline: keepOffline);
		keepMediaOffline = keepOffline;
		await save();
	}

	@override
	Future<void> delete() async {
		// Don't delete cached thread, it will be cleaned up next launch
		// This allows time to undo safely
		if (keepMediaOffline) {
			AttachmentCache.preloadFor(this)?.cancel();
			await AttachmentCache.moveThreadMedia(this, keepOffline: false);
		}
		await super.delete();
	}

	Future<void> restore() async {
		if (keepMediaOffline) {
			await AttachmentCache.moveThreadMedia(this, keepOffline: true);
		}
		await Persistence.sharedThreadStateBox.put(boxKey, this);
	}

	ThreadIdentifier get identifier => ThreadIdentifier(boardKey.s, id);
	
	ThreadWatch? get threadWatch => imageboard?.notifications.getThreadWatch(identifier);

	String get boxKey => '$imageboardKey/${boardKey.s}/$id';

	PostSortingMethod get effectivePostSortingMethod =>
		postSortingMethod ??
		imageboard?.persistence.browserState.postSortingMethodPerBoard[boardKey] ??
		imageboard?.persistence.browserState.postSortingMethod ??
		PostSortingMethod.none;
	
	@override
	PersistentThreadState get value => this;
}

@HiveType(typeId: 4)
class PostReceipt implements PostDeletionParams {
	@override
	@HiveField(0)
	final String password;
	@override
	@HiveField(1)
	final int id;
	@HiveField(2, defaultValue: '')
	final String name;
	@HiveField(3, defaultValue: '')
	final String options;
	@HiveField(4)
	final DateTime? time;
	@HiveField(5, defaultValue: true)
	bool markAsYou;
	@HiveField(6, defaultValue: false)
	bool spamFiltered;
	@HiveField(7)
	String? ip;
	@HiveField(8)
	DraftPost? post;
	PostReceipt({
		required this.password,
		required this.id,
		required this.name,
		required this.options,
		required this.time,
		required this.post,
		this.markAsYou = true,
		this.spamFiltered = false,
		this.ip
	});
	@override
	String toString() => 'PostReceipt(id: $id, password: $password, name: $name, options: $options, time: $time, markAsYou: $markAsYou, spamFiltered: $spamFiltered, ip: $ip, post: $post)';
}

@HiveType(typeId: 18)
class SavedAttachment implements Filterable {
	@HiveField(0)
	final Attachment attachment;
	@HiveField(1)
	final DateTime savedTime;
	@HiveField(2, merger: SetLikePrimitiveListMerger<int>())
	final List<int> tags;
	@HiveField(3)
	String? savedExt;
	@HiveField(4)
	String? overrideFilenameWithoutExtension;
	SavedAttachment({
		required this.attachment,
		required this.savedTime,
		List<int>? tags,
		required this.savedExt
	}) : tags = tags ?? [];

	static final _badPathCharacters = RegExp(r'[/:]');

	File get file {
		final base = Persistence.savedAttachmentsDirectory.child(attachment.globalId.replaceAll(_badPathCharacters, '_'));
		if (savedExt == null) {
			// Not yet fixed
			return File('$base${attachment.ext == '.webm' ? '.mp4' : attachment.ext}');
		}
		return File('$base$savedExt');
	}

	@override
	String toString() => 'SavedAttachment($attachment)';

	@override
	String get board => attachment.board;

	String? get overrideFilename {
		if (overrideFilenameWithoutExtension case final customName?) {
			return '$customName${savedExt ?? attachment.ext}';
		}
		return null;
	}
	
	@override
	String? getFilterFieldText(String fieldName) {
		switch (fieldName) {
			case 'filename':
				return overrideFilename ?? attachment.filename;
			case 'dimensions':
				return '${attachment.width}x${attachment.height}';
			case 'md5':
				return attachment.md5;
			default:
				return null;
		}
	}
	
	@override
	bool get hasFile => true;
	
	@override
	int get id => 0;

	@override
	bool get isDeleted => false;

	@override
	bool get isSticky => false;

	@override
	bool get isThread => false;

	@override
	Iterable<String> get md5s => [attachment.md5];

	@override
	Iterable<int> get repliedToIds => const [];

	@override
	int get replyCount => 0;

	@override
	int get threadId => 0;

	@override
	DateTime? get time => null;
}

@HiveType(typeId: 19)
class SavedPost {
	@HiveField(0)
	Post post;
	@HiveField(1)
	final DateTime savedTime;
	@HiveField(2, isDeprecated: true)
	Thread? deprecatedThread;

	SavedPost({
		required this.post,
		required this.savedTime
	});
}

void _readHookPersistentBrowserTabFields(List<dynamic> fields) {
	// Migrate .board from ImageboardBoard? -> String?
	if (fields[PersistentBrowserTabFields.kBoard] case final ImageboardBoard board) {
		fields[PersistentBrowserTabFields.kBoard] = board.name;
	}
}

@HiveType(typeId: 21, readHook: _readHookPersistentBrowserTabFields)
class PersistentBrowserTab extends EasyListenable {
	@HiveField(0)
	String? board;
	BoardKey? get boardKey => switch (board) {
		String b => ImageboardBoard.getKey(b),
		null => null
	};
	@HiveField(1)
	ThreadIdentifier? thread;
	@HiveField(2)
	String? deprecatedDraftThread;
	@HiveField(3)
	String? deprecatedDraftSubject;
	@HiveField(4)
	String? imageboardKey;
	String? get threadStateBoxKey {
		if (imageboardKey == null || thread == null) {
			return null;
		}
		return Persistence.getThreadStateBoxKey(imageboardKey!, thread!);
	}
	Imageboard? get imageboard => imageboardKey == null ? null : ImageboardRegistry.instance.getImageboard(imageboardKey!);
	// Do not persist
	ThreadPageState? threadPageState;
	// Do not persist
	final Map<ThreadIdentifier, int> initialPostId = {};
	// Do not persist
	final Map<ThreadIdentifier, String> initiallyHintArchive = {};
	// Do not persist
	final Map<ThreadIdentifier, String> initiallyForceArchive = {};
	// Do not persist
	final tabKey = GlobalKey(debugLabel: 'PersistentBrowserTab.tabKey');
	// Do not persist
	final boardPageKey = GlobalKey<BoardPageState>(debugLabel: 'PersistentBrowserTab.boardKey');
	// Do not persist
	final incognitoProviderKey = GlobalKey(debugLabel: 'PersistentBrowserTab.incognitoProviderKey');
	// Do not persist
	final masterDetailKey = GlobalKey<MultiMasterDetailPage1State<ThreadIdentifier>>(debugLabel: 'PersistentBrowserTab.masterDetailKey');
	// Do not persist
	final unseen = ValueNotifier(0);
	// Do not persist
	final unseenYous = ValueNotifier(0);
	@HiveField(5)
	String? deprecatedDraftOptions;
	@HiveField(6)
	String? deprecatedDraftFilePath;
	@HiveField(7)
	String? initialSearch;
	@HiveField(8)
	CatalogVariant? catalogVariant;
	@HiveField(9, defaultValue: false)
	bool incognito;
	// Do not persist
	ThreadIdentifier? threadForPullTab;
	/// For ease of merging
	@HiveField(10, defaultValue: '')
	String id;
	@HiveField(11)
	DraftPost? draft;
	@HiveField(12, defaultValue: null)
	String? openerTabId;

	PersistentBrowserTab({
		this.board,
		this.thread,
		this.deprecatedDraftThread = '',
		this.deprecatedDraftSubject = '',
		this.imageboardKey,
		this.deprecatedDraftOptions = '',
		this.deprecatedDraftFilePath,
		this.initialSearch,
		this.catalogVariant,
		this.incognito = false,
		String id = '',
		this.draft,
		this.openerTabId
	}) : id = id.isEmpty ? const Uuid().v4() : id;

	IncognitoPersistence? incognitoPersistence;
	Persistence? get persistence => incognitoPersistence ?? imageboard?.persistence;

	Future<void> initialize() async {
		if (incognito && imageboardKey != null) {
			final persistence = ImageboardRegistry.instance.getImageboardUnsafe(imageboardKey!)?.persistence;
			if (persistence != null) {
				incognitoPersistence = IncognitoPersistence(persistence);
				if (thread != null) {
					// ensure state created before accessing
					incognitoPersistence!.getThreadState(thread!);
				}
			}
		}
		else if (thread != null) {
			final state = persistence?.getThreadStateIfExists(thread!);
			if (state != null && state.unseenPostIds.data.isNotEmpty) {
				await state.ensureThreadLoaded(preinit: false, syncIO: true);
			}
		}
	}

	@override
	void didUpdate() {
		if (incognito && imageboard != null && imageboard!.persistence != incognitoPersistence?.parent) {
			incognitoPersistence?.dispose();
			incognitoPersistence = IncognitoPersistence(imageboard!.persistence);
		}
		else if (!incognito) {
			incognitoPersistence?.dispose();
			incognitoPersistence = null;
		}
		super.didUpdate();
	}

	Future<void> mutate(FutureOr<void> Function(PersistentBrowserTab tab) mutator) async {
		await mutator(this);
		runWhenIdle(const Duration(seconds: 1), Persistence.saveTabs);
	}

	@override
	String toString() => 'PersistentBrowserTab($imageboardKey, $board, $thread)';

	static const listMerger = MapLikeListMerger<PersistentBrowserTab, String>(
		childMerger: AdaptedMerger<PersistentBrowserTab>(PersistentBrowserTabAdapter.kTypeId),
		keyer: PersistentBrowserTabFields.getId,
		maintainOrder: true
	);
}

void _readHookPersistentBrowserStateFields(List<dynamic> fields) {
	// deprecatedHiddenImageMD5s (no generated metadata)
	if (fields[6] case List list) {
		fields[6] = list.toSet();
	}
	else if (fields[6] == null) {
		fields[6] = <String>{};
	}
}

@HiveType(typeId: 22, readHook: _readHookPersistentBrowserStateFields)
class PersistentBrowserState {
	@HiveField(0, merger: PersistentBrowserTab.listMerger)
	List<PersistentBrowserTab> deprecatedTabs;
	@HiveField(2, defaultValue: <String, List<int>>{}, merger: MapMerger<BoardKey, List<int>>(
		SetLikePrimitiveListMerger()
	))
	final Map<BoardKey, List<int>> hiddenIds;
	@HiveField(3, defaultValue: <String>[], merger: OrderedSetLikePrimitiveListMerger<BoardKey>())
	final List<BoardKey> favouriteBoards;
	@HiveField(5, defaultValue: <String, List<int>>{}, merger: MapMerger<BoardKey, List<int>>(
		SetLikePrimitiveListMerger()
	))
	final Map<BoardKey, List<int>> autosavedIds;
	@HiveField(6, defaultValue: <String>{}, isDeprecated: true)
	final Set<String> deprecatedHiddenImageMD5s;
	@HiveField(7, defaultValue: <String, String>{})
	Map<String, String> loginFields;
	@HiveField(8)
	String notificationsId;
	@HiveField(10, defaultValue: <ThreadWatch>[], isDeprecated: true)
	List<ThreadWatch> deprecatedThreadWatches;
	@HiveField(11, defaultValue: <BoardWatch>[], merger: MapLikeListMerger<BoardWatch, String>(
		childMerger: AdaptedMerger(BoardWatchAdapter.kTypeId),
		keyer: BoardWatchFields.getBoard
	))
	List<BoardWatch> boardWatches;
	@HiveField(12, defaultValue: false)
	bool notificationsMigrated;
	@HiveField(13, defaultValue: <String, ThreadSortingMethod>{}, isDeprecated: true)
	final Map<String, ThreadSortingMethod> deprecatedBoardSortingMethods;
	@HiveField(14, defaultValue: <String, bool>{}, isDeprecated: true)
	final Map<String, bool> deprecatedBoardReverseSortings;
	@HiveField(16)
	bool? useTree;
	@HiveField(17, defaultValue: <String, CatalogVariant>{})
	final Map<BoardKey, CatalogVariant> catalogVariants;
	@HiveField(18, defaultValue: <String, String>{})
	final Map<BoardKey, String> postingNames;
	@HiveField(19, defaultValue: false)
	bool treeModeInitiallyCollapseSecondLevelReplies;
	@HiveField(20, defaultValue: false)
	bool treeModeCollapsedPostsShowBody;
	@HiveField(21)
	bool? useCatalogGrid;
	@HiveField(22, defaultValue: <String, bool>{})
	final Map<BoardKey, bool> useCatalogGridPerBoard;
	@HiveField(23, defaultValue: <ThreadIdentifier, ThreadWatch>{})
	Map<ThreadIdentifier, ThreadWatch> threadWatches;
	@HiveField(24, defaultValue: true)
	bool treeModeRepliesToOPAreTopLevel;
	@HiveField(25, defaultValue: <String, List<int>>{}, merger: MapMerger<BoardKey, List<int>>(
		SetLikePrimitiveListMerger()
	))
	final Map<BoardKey, List<int>> overrideShowIds;
	@HiveField(26, defaultValue: true)
	bool treeModeNewRepliesAreLinear;
	@HiveField(27, defaultValue: <String, List<int>>{}, merger: MapMerger<BoardKey, List<int>>(
		SetLikePrimitiveListMerger()
	))
	final Map<BoardKey, List<int>> autowatchedIds;
	@HiveField(28, defaultValue: [], merger: OrderedSetLikePrimitiveListMerger())
	final List<DraftPost> outbox;
	@HiveField(29, defaultValue: <String>{}, merger: PrimitiveSetMerger())
	final Set<String> disabledArchiveNames;
	@HiveField(30)
	PostSortingMethod? postSortingMethod;
	@HiveField(31, defaultValue: {})
	final Map<BoardKey, PostSortingMethod> postSortingMethodPerBoard;
	@HiveField(32, defaultValue: {})
	final Map<BoardKey, String> downloadSubfoldersPerBoard;
	@HiveField(33, defaultValue: {})
	final Map<BoardKey, ImageboardBoardFlag> postingFlags;
	@HiveField(34, defaultValue: false)
	bool filesPerPostMigrated;
	
	PersistentBrowserState({
		this.deprecatedTabs = const [],
		required this.hiddenIds,
		required this.favouriteBoards,
		required this.autosavedIds,
		required this.autowatchedIds,
		required this.deprecatedHiddenImageMD5s,
		required this.loginFields,
		String? notificationsId,
		this.deprecatedThreadWatches = const [],
		required this.threadWatches,
		required this.boardWatches,
		required this.notificationsMigrated,
		required this.deprecatedBoardSortingMethods,
		required this.deprecatedBoardReverseSortings,
		required this.catalogVariants,
		required this.postingNames,
		this.useTree,
		this.treeModeInitiallyCollapseSecondLevelReplies = false,
		this.treeModeCollapsedPostsShowBody = false,
		this.treeModeRepliesToOPAreTopLevel = true,
		this.useCatalogGrid,
		required this.useCatalogGridPerBoard,
		required this.overrideShowIds,
		this.treeModeNewRepliesAreLinear = true,
		required this.outbox,
		required this.disabledArchiveNames,
		this.postSortingMethod,
		required this.postSortingMethodPerBoard,
		required this.downloadSubfoldersPerBoard,
		required this.postingFlags,
		required this.filesPerPostMigrated
	}) : notificationsId = notificationsId ?? (const Uuid()).v4();

	final Map<BoardKey, Filter> _catalogFilters = {};
	Filter getCatalogFilter(BoardKey board) {
		return _catalogFilters.putIfAbsent(board, () => FilterCache(IDFilter(
			hideIds: hiddenIds[board]?.toSet() ?? {},
			showIds: overrideShowIds[board]?.toSet() ?? {}
		)));
	}
	
	bool? getThreadHiding(ThreadIdentifier thread) {
		if (overrideShowIds[thread.boardKey]?.contains(thread.id) ?? false) {
			return false;
		}
		if (hiddenIds[thread.boardKey]?.contains(thread.id) ?? false) {
			return true;
		}
		return null;
	}

	void setThreadHiding(ThreadIdentifier thread, bool? hiding) {
		switch (hiding) {
			case true:
				final map = hiddenIds.putIfAbsent(thread.boardKey, () => []);
				if (!map.contains(thread.id)) {
					map.add(thread.id);
				}
				overrideShowIds[thread.boardKey]?.remove(thread.id);
				break;
			case false:
				final map = overrideShowIds.putIfAbsent(thread.boardKey, () => []);
				if (!map.contains(thread.id)) {
					map.add(thread.id);
				}
				hiddenIds[thread.boardKey]?.remove(thread.id);
				break;
			case null:
				hiddenIds[thread.boardKey]?.remove(thread.id);
				overrideShowIds[thread.boardKey]?.remove(thread.id);
				break;
		}
		_catalogFilters.remove(thread.boardKey);
	}
}

class EfficientlyStoredIntSet {
	Iterable<int> _data;
	EfficientlyStoredIntSet(this._data);
	
	Set<int> get data {
		if (_data case final Set<int> s) {
			return s;
		}
		// Set.of is expensive, wait until it is needed
		return _data = Set.of(_data);
	}
}

class EfficientlyStoredIntSetFields {
	static Set<int> getData(EfficientlyStoredIntSet x) => x.data;
	static const data = ReadOnlyHiveFieldAdapter(
		fieldName: 'data',
		fieldNumber: 0,
		getter: getData,
		merger: SetMerger<int>(PrimitiveMerger())
	);
}

class EfficientlyStoredIntSetAdapter extends TypeAdapter<EfficientlyStoredIntSet> {
	const EfficientlyStoredIntSetAdapter();

	static const int kTypeId = 40;

  @override
  final int typeId = kTypeId;

	@override
	final fields = const {
		0: EfficientlyStoredIntSetFields.data
	};

  @override
  EfficientlyStoredIntSet read(BinaryReader reader) {
    final format = reader.readByte();
		final exactInts = format & 0x80 != 0;
		final intWidth = format & 0x7f;
		if (intWidth == 0) {
			return EfficientlyStoredIntSet({});
		}
		final numDiffs = reader.readWord();
		final diffBase = exactInts ? reader.readInt64() : reader.readInt();
		final out = List.filled(numDiffs + 1, 0, growable: false);
		out[numDiffs] = diffBase;
		if (intWidth == 2) {
			for (int i = 0; i < numDiffs; i++) {
				out[i] = diffBase + reader.readWord();
			}
		}
		else if (intWidth == 4) {
			for (int i = 0; i < numDiffs; i++) {
				out[i] = diffBase + reader.readUint32();
			}
		}
		else if (intWidth == 8) {
			for (int i = 0; i < numDiffs; i++) {
				out[i] = diffBase + (exactInts ? reader.readInt64() : reader.readInt());
			}
		}
		else {
			throw UnsupportedError('Set-int width $intWidth not allowed');
		}
		return EfficientlyStoredIntSet(out);
  }

  @override
  void write(BinaryWriter writer, EfficientlyStoredIntSet obj) {
		if (obj._data.isEmpty) {
			writer.writeByte(0);
			return;
		}
		final sorted = obj._data.toList()..sort();
		final diffs = List.generate(sorted.length - 1, (i) => sorted[i + 1] - sorted.first);
		final int intWidth;
		if ((diffs.tryLast ?? 0) < 0xFFFF) {
			intWidth = 2;
		}
		else if ((diffs.tryLast ?? 0) < 0xFFFFFFFF) {
			intWidth = 4;
		}
		else {
			intWidth = 8;
		}
		// High bit versions the base and wide differences as exact int64 values.
		writer.writeByte(0x80 | intWidth);
		writer.writeWord(diffs.length);
		writer.writeInt64(sorted.first);
		if (intWidth == 2) {
			for (final diff in diffs) {
				writer.writeWord(diff);
			}
		}
		else if (intWidth == 4) {
			for (final diff in diffs) {
				writer.writeUint32(diff);
			}
		}
		else if (intWidth == 8) {
			for (final diff in diffs) {
				writer.writeInt64(diff);
			}
		}
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EfficientlyStoredIntSetAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}

extension PseudoCookies on CookieJar {
	static const kDomain = 'chancepseudo.com';
	static final _pseudoCookieUri = Uri.https(kDomain);
	static const _expiresOffset = Duration(days: 1000);

	Future<String?> readPseudoCookie(String key) async {
		final cookies = await loadForRequest(_pseudoCookieUri);
		return cookies.tryFirstWhere((c) => c.name == key)?.value;
	}

	Future<DateTime?> readPseudoCookieTime(String key) async {
		final cookies = await loadForRequest(_pseudoCookieUri);
		return cookies.tryFirstWhere((c) => c.name == key)?.expires?.subtract(_expiresOffset);
	}

	Future<void> writePseudoCookie(String key, String value) async {
		await saveFromResponse(_pseudoCookieUri, [Cookie(key, value)..expires = DateTime.now().add(_expiresOffset)]);
	}

	Future<void> deletePseudoCookie(String key) async {
		final toSave = await loadForRequest(_pseudoCookieUri);
		toSave.removeWhere((c) => c.name == key);
		await this.delete(_pseudoCookieUri);
		await saveFromResponse(_pseudoCookieUri, toSave);
	}
}

extension CustomDeletion on CookieJar {
	Future<void> deletePreservingCloudflare(Uri uri, [bool withDomainSharedCookie = false]) async {
		final toSave = (await loadForRequest(uri)).where((cookie) {
			return cookie.name == 'cf_clearance';
		}).toList();
		await this.delete(uri, withDomainSharedCookie);
		await saveFromResponse(uri, toSave);
	}
	Future<void> deleteWhere(Uri uri, bool Function(Cookie) where, [bool withDomainSharedCookie = false]) async {
		final toSave = (await loadForRequest(uri)).where((cookie) {
			return !where(cookie);
		}).toList();
		await this.delete(uri, withDomainSharedCookie);
		await saveFromResponse(uri, toSave);
	}
}
