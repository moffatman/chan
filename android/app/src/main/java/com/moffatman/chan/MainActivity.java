package com.moffatman.chan;

import android.annotation.SuppressLint;
import android.app.AlarmManager;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.UriPermission;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.provider.DocumentsContract;
import android.util.Base64;
import android.view.WindowManager;
import android.webkit.MimeTypeMap;
import android.util.Log;
import android.webkit.WebSettings;

import androidx.activity.result.ActivityResultLauncher;
import androidx.activity.result.contract.ActivityResultContracts.CreateDocument;
import androidx.activity.result.contract.ActivityResultContracts.OpenDocumentTree;
import androidx.annotation.NonNull;
import androidx.documentfile.provider.DocumentFile;

import com.google.firebase.messaging.FirebaseMessaging;
import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;

import io.flutter.embedding.android.FlutterFragment;
import io.flutter.embedding.android.FlutterFragmentActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.FlutterShellArgs;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

public class MainActivity extends FlutterFragmentActivity {
    private static final String STORAGE_CHANNEL = "com.moffatman.chan/storage";
    private static final String ANDROID_CHANNEL = "com.moffatman.chan/android";
    private static final String NOTIFICATIONS_CHANNEL = "com.moffatman.chan/notifications";
    private static volatile MethodChannel notificationsChannel;
    private static final String CLIPBOARD_CHANNEL = "com.moffatman.chan/clipboard";

    private static final String AUDIO_CHANNEL = "com.moffatman.chan/audio";
    private static final String USER_AGENT_CHANNEL = "com.moffatman.chan/userAgent";
    private static final String LAUNCH_URL_CHANNEL = "com.moffatman.chan/launchUrl";
    private MethodChannel.Result folderResult;

    private MethodChannel.Result saveFileAsResult;
    private String newDocumentSourcePath;
    private FlutterFragment lastFragment;
    private static int LEGACY_STATUS_BAR_FLAGS =
            WindowManager.LayoutParams.FLAG_TRANSLUCENT_STATUS
            | WindowManager.LayoutParams.FLAG_TRANSLUCENT_NAVIGATION;

    private DocumentFile fastFindFile(DocumentFile parent, String name) {
        try {
            // Android does this when saving. So we need to look for the expected name.
            String effectiveName = name.replaceAll("[\\\\/:*?\"<>|]", "_");
            try (Cursor cursor = getContentResolver().query(DocumentsContract.buildChildDocumentsUriUsingTree(
                    parent.getUri(),
                    DocumentsContract.getDocumentId(parent.getUri())
            ), new String[]{
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
            }, null, null, null)) {
                while (cursor.moveToNext()) {
                    if (effectiveName.equals(cursor.getString(1))) {
                        return DocumentFile.fromTreeUri(getApplicationContext(), DocumentsContract.buildDocumentUriUsingTree(parent.getUri(), cursor.getString(0)));
                    }
                }
            }
        }
        catch (Exception e) {
            Log.w("fastFindFile", "Got exception", e);
        }
        return null;
    }

    private static void setFragmentArgsForImpeller(FlutterFragment fragment, boolean impeller) {
        Bundle arguments = fragment.getArguments();
        if (arguments == null) {
            arguments = new Bundle();
            fragment.setArguments(arguments);
        }
        // Stolen from engine
        final String ARG_FLUTTER_INITIALIZATION_ARGS = "initialization_args";
        List<String> newShellArgs = new ArrayList<>();
        String[] existingShellArgs = arguments.getStringArray(ARG_FLUTTER_INITIALIZATION_ARGS);
        if (existingShellArgs != null) {
            newShellArgs.addAll(Arrays.asList(existingShellArgs));
            newShellArgs.remove(FlutterShellArgs.ARG_ENABLE_IMPELLER);
            newShellArgs.remove(FlutterShellArgs.ARG_DISABLE_IMPELLER);
        }
        if (impeller) {
            newShellArgs.add(FlutterShellArgs.ARG_ENABLE_IMPELLER);
        }
        else {
            newShellArgs.add(FlutterShellArgs.ARG_DISABLE_IMPELLER);
        }
        arguments.putStringArray(ARG_FLUTTER_INITIALIZATION_ARGS, newShellArgs.toArray(new String[0]));
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
        if (getSharedPreferences("legacyStatusBars", Context.MODE_PRIVATE).getBoolean("legacyStatusBars", false)) {
            // These are "deprecated" but seem to be needed to use transparent bars
            getWindow().addFlags(LEGACY_STATUS_BAR_FLAGS);
        }
        super.onCreate(savedInstanceState);
    }

    private static Map<String, String> takeFcmNotification(Intent intent) {
        Bundle extras = intent == null ? null : intent.getExtras();
        if (extras == null || extras.getString("google.message_id") == null) {
            return null;
        }
        intent.removeExtra("google.message_id");
        return new RemoteMessage(extras).getData();
    }

    @Override
    public void onNewIntent(@NonNull Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        MethodChannel channel = notificationsChannel;
        if (channel != null) {
            Map<String, String> data = takeFcmNotification(intent);
            if (data != null) {
                channel.invokeMethod("fcmNotificationOpened", data);
            }
        }
    }

    @Override
    public void cleanUpFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        notificationsChannel = null;
        super.cleanUpFlutterEngine(flutterEngine);
    }

    public static class MessagingService extends FirebaseMessagingService {
        @Override
        public void onMessageReceived(@NonNull RemoteMessage message) {
            forward("fcmMessage", message.getData());
        }

        @Override
        public void onNewToken(@NonNull String token) {
            forward("fcmTokenChanged", token);
        }

        private void forward(String method, Object value) {
            new Handler(Looper.getMainLooper()).post(() -> {
                MethodChannel channel = notificationsChannel;
                if (channel != null) {
                    channel.invokeMethod(method, value);
                }
            });
        }
    }

    @NonNull
    @Override
    protected FlutterFragment createFlutterFragment() {
        FlutterFragment fragment = super.createFlutterFragment();
        setFragmentArgsForImpeller(fragment, getSharedPreferences("impeller", Context.MODE_PRIVATE).getBoolean("impeller", true));
        lastFragment = fragment;
        return fragment;
    }

    @SuppressLint("WrongConstant")
    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        ActivityResultLauncher<Uri> getFolder = registerForActivityResult(new OpenDocumentTree() {
            @Override
            @NonNull
            public Intent createIntent(@NonNull Context context, Uri input) {
                Intent intent = super.createIntent(context, input);
                intent.addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION |
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION |
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION |
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
                );
                return intent;
            }
        }, uri -> {
            if (uri != null) {
                getContentResolver().takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                );
                if (folderResult != null) {
                    folderResult.success(uri.toString());
                    return;
                }
            }
            if (folderResult != null) {
                folderResult.success(null);
            }
        });
        ActivityResultLauncher<String> newDocument = registerForActivityResult(new CreateDocument("*/*") {
            @Override
            @NonNull
            public Intent createIntent(@NonNull Context context, String input) {
                Intent intent = super.createIntent(context, input);
                if (input.endsWith(".png")) {
                    intent.setType("image/png");
                }
                else if (input.endsWith(".jpg") || input.endsWith(".jpeg")) {
                    intent.setType("image/jpeg");
                }
                else if (input.endsWith(".gif")) {
                    intent.setType("image/gif");
                }
                else if (input.endsWith(".mp4")) {
                    intent.setType("video/mp4");
                }
                else if (input.endsWith(".webm")) {
                    intent.setType("video/webm");
                }
                else if (input.endsWith(".mp3")) {
                    intent.setType("audio/mp3");
                }
                return intent;
            }
        }, uri -> {
            if (saveFileAsResult == null) {
                Log.e("newDocument", "saveFileAsResult was null!");
                return;
            }
            if (uri == null) {
                saveFileAsResult.success(null);
                return;
            }
            try {
                ParcelFileDescriptor destinationFileDescriptor = getContentResolver().openFileDescriptor(uri, "w");
                File sourceFile = new File(newDocumentSourcePath);
                FileOutputStream destinationWriteStream = new FileOutputStream(destinationFileDescriptor.getFileDescriptor());
                FileInputStream sourceReadStream = new FileInputStream(sourceFile);
                byte[] buffer = new byte[4096];
                int len;
                while ((len = sourceReadStream.read(buffer, 0, 4096)) > 0) {
                    destinationWriteStream.write(buffer, 0, len);
                }
                destinationWriteStream.close();
                destinationFileDescriptor.close();
                sourceReadStream.close();
                saveFileAsResult.success(uri.toString());
            }
            catch (IOException e) {
                saveFileAsResult.error("FileNotFound", e.getMessage(), null);
            }
        });
        super.configureFlutterEngine(flutterEngine);
        BinaryMessenger.TaskQueue storageTaskQueue = flutterEngine.getDartExecutor().getBinaryMessenger().makeBackgroundTaskQueue();
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), STORAGE_CHANNEL, StandardMethodCodec.INSTANCE, storageTaskQueue).setMethodCallHandler(
                (call, result) -> {
                    if (call.method.equals("pickDirectory")) {
                        System.out.println(getContentResolver().getPersistedUriPermissions());
                        this.folderResult = result;
                        getFolder.launch(Uri.fromFile(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS)));
                    }
                    else if (call.method.equals("saveFile")) {
                        try {
                            String sourcePath = call.argument("sourcePath");
                            String destinationDir = call.argument("destinationDir");
                            List<String> destinationSubfolders = call.argument("destinationSubfolders");
                            String destinationName = call.argument("destinationName");
                            Uri destination = Uri.parse(destinationDir);
                            boolean sufficientPermission = false;
                            for (UriPermission permission : getContentResolver().getPersistedUriPermissions()) {
                                if (permission.getUri().equals(destination)) {
                                    sufficientPermission = permission.isWritePermission() && permission.isReadPermission();
                                }
                            }
                            if (!sufficientPermission) {
                                result.error("InsufficientPermission", "Permissions not enough or have expired", null);
                                return;
                            }
                            DocumentFile dir = DocumentFile.fromTreeUri(this, destination);
                            if (!dir.exists()) {
                                result.error("DirectoryNotFound", "Supplied directory does not exist", null);
                                return;
                            }
                            for (String subdirName : destinationSubfolders) {
                                DocumentFile subdir = fastFindFile(dir, subdirName);
                                if (subdir != null && subdir.isDirectory()) {
                                    dir = subdir;
                                }
                                else {
                                    dir = dir.createDirectory(subdirName);
                                }
                            }
                            int dotPos = destinationName.lastIndexOf('.');
                            if (dotPos == -1) {
                                result.error("FilenameProblem", "Supplied filename has no file extension", null);
                            }
                            String mimeType = MimeTypeMap.getSingleton().getMimeTypeFromExtension(destinationName.substring(dotPos + 1));
                            String nameWithoutExtension = destinationName.substring(0, dotPos);
                            DocumentFile file = dir.createFile(mimeType, nameWithoutExtension);
                            // Android fails to create a unique filename if
                            // there is already ['name.ext', 'name (1).ext', ..., 'name (32).ext']
                            for (int i = 33; file == null; i += 32) {
                                // Although this creates ['name (33).ext', 'name (33) (1).ext', ... 'name (65).ext'],
                                // it's better than a crash
                                file = dir.createFile(mimeType, String.format("%s (%d)", nameWithoutExtension, i));
                            }
                            ParcelFileDescriptor destinationFileDescriptor = getContentResolver().openFileDescriptor(file.getUri(), "w");
                            File sourceFile = new File(sourcePath);
                            FileOutputStream destinationWriteStream = new FileOutputStream(destinationFileDescriptor.getFileDescriptor());
                            FileInputStream sourceReadStream = new FileInputStream(sourceFile);
                            byte[] buffer = new byte[4096];
                            int len;
                            while ((len = sourceReadStream.read(buffer, 0, 4096)) > 0) {
                                destinationWriteStream.write(buffer, 0, len);
                            }
                            destinationWriteStream.close();
                            destinationFileDescriptor.close();
                            sourceReadStream.close();
                            result.success(file.getName());
                        }
                        catch (FileNotFoundException e) {
                            result.error("FileNotFound", e.getMessage(), null);
                        }
                        catch (IOException e) {
                            result.error("IOException", e.getMessage(), null);
                        }
                    }
                    else if (call.method.equals("saveFileAs")) {
                        this.saveFileAsResult = result;
                        this.newDocumentSourcePath = call.argument("sourcePath");
                        String destinationName = call.argument("destinationName");
                        newDocument.launch(destinationName);
                    }
                    else if (call.method.equals("getPickerList")) {
                        PackageManager pm = getApplicationContext().getPackageManager();
                        Intent intent = new Intent(Intent.ACTION_GET_CONTENT);
                        intent.addCategory(Intent.CATEGORY_OPENABLE);
                        intent.setType("image/*,video/*");
                        result.success(pm.queryIntentActivities(intent, 0).stream().map(resolveInfo -> {
                            Drawable icon = resolveInfo.loadIcon(pm);
                            Bitmap bitmap = null;
                            if (icon instanceof BitmapDrawable) {
                                bitmap = ((BitmapDrawable)icon).getBitmap();
                            }
                            if (bitmap == null) {
                                if (icon.getIntrinsicWidth() <= 0 || icon.getIntrinsicHeight() <= 0) {
                                    bitmap = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888);
                                }
                                else {
                                    bitmap = Bitmap.createBitmap(icon.getIntrinsicWidth(), icon.getIntrinsicHeight(), Bitmap.Config.ARGB_8888);
                                }
                                Canvas canvas = new Canvas(bitmap);
                                icon.setBounds(0, 0, canvas.getWidth(), canvas.getHeight());
                                icon.draw(canvas);
                            }
                            ByteArrayOutputStream os = new ByteArrayOutputStream();
                            bitmap.compress(Bitmap.CompressFormat.PNG, 100, os);
                            return Map.of(
                                    "package", resolveInfo.activityInfo.packageName,
                                    "label", pm.getApplicationLabel(resolveInfo.activityInfo.applicationInfo).toString(),
                                    "icon", Base64.encodeToString(os.toByteArray(), Base64.NO_WRAP)
                            );
                        }).collect(Collectors.toList()));
                    }
                    else {
                        result.notImplemented();
                    }
                }
        );
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), ANDROID_CHANNEL).setMethodCallHandler(
                (call, result) -> {
                    if (call.method.equals("getImpeller")) {
                        result.success(getSharedPreferences("impeller", Context.MODE_PRIVATE).getBoolean("impeller", true));
                    }
                    else if (call.method.equals("setImpeller")) {
                        SharedPreferences.Editor editor = getSharedPreferences("impeller", Context.MODE_PRIVATE).edit();
                        boolean enabled = call.argument("enabled");
                        editor.putBoolean("impeller", enabled);
                        editor.commit();
                        result.success(null);
                        finish();
                        android.os.Process.killProcess(android.os.Process.myPid());
                    }
                    else if (call.method.equals("getLegacyStatusBars")) {
                        result.success(getSharedPreferences("legacyStatusBars", Context.MODE_PRIVATE).getBoolean("legacyStatusBars", false));
                    }
                    else if (call.method.equals("setLegacyStatusBars")) {
                        SharedPreferences.Editor editor = getSharedPreferences("legacyStatusBars", Context.MODE_PRIVATE).edit();
                        boolean enabled = call.argument("enabled");
                        editor.putBoolean("legacyStatusBars", enabled);
                        editor.commit();
                        if (enabled) {
                            getWindow().addFlags(LEGACY_STATUS_BAR_FLAGS);
                        }
                        else {
                            getWindow().clearFlags(LEGACY_STATUS_BAR_FLAGS);
                        }
                        result.success(null);
                    }
                    else if (call.method.equals("canOpenGoogleTranslate")) {
                        try {
                            getApplicationContext().getPackageManager().getPackageInfo("com.google.android.apps.translate", 0);
                            result.success(true);
                        } catch (PackageManager.NameNotFoundException e) {
                            result.success(false);
                        } catch (Exception e) {
                            result.error("JAVA_EXCEPTION", e.getMessage(), null);
                        }
                    }
                    else if (call.method.equals("openGoogleTranslate")) {
                        try {
                            Intent intent = new Intent(Intent.ACTION_PROCESS_TEXT);
                            intent.setType("text/plain");
                            intent.putExtra(Intent.EXTRA_PROCESS_TEXT, (String) call.argument("text"));
                            intent.putExtra(Intent.EXTRA_PROCESS_TEXT_READONLY, true);
                            startActivity(intent);
                            result.success(null);
                        } catch (Exception e) {
                            result.error("JAVA_EXCEPTION", e.getMessage(), null);
                        }
                    }
                    else {
                        result.notImplemented();
                    }
                }
        );
        notificationsChannel = new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), NOTIFICATIONS_CHANNEL);
        notificationsChannel.setMethodCallHandler(
                (call, result) -> {
                    if (call.method.equals("isFcmAvailable")) {
                        try {
                            result.success(getPackageManager().getApplicationInfo("com.google.android.gms", 0).enabled);
                        } catch (PackageManager.NameNotFoundException e) {
                            result.success(false);
                        }
                    }
                    else if (call.method.equals("getFcmToken")) {
                        FirebaseMessaging messaging = FirebaseMessaging.getInstance();
                        messaging.getToken().addOnCompleteListener(task -> {
                            if (task.isSuccessful()) {
                                result.success(task.getResult());
                            } else {
                                result.error("FCM_REGISTRATION", String.valueOf(task.getException()), null);
                            }
                        });
                    }
                    else if (call.method.equals("enableFcmDelegation")) {
                        FirebaseMessaging.getInstance().setNotificationDelegationEnabled(true)
                                .addOnCompleteListener(task -> result.success(null));
                    }
                    else if (call.method.equals("deleteFcmToken")) {
                        FirebaseMessaging messaging = FirebaseMessaging.getInstance();
                        messaging.setNotificationDelegationEnabled(false)
                                .continueWithTask(delegation -> messaging.deleteToken())
                                .addOnCompleteListener(task -> {
                                    if (task.isSuccessful()) {
                                        result.success(null);
                                    } else {
                                        result.error("FCM_UNREGISTRATION", String.valueOf(task.getException()), null);
                                    }
                                });
                    }
                    else if (call.method.equals("getInitialFcmNotification")) {
                        result.success(takeFcmNotification(getIntent()));
                    }
                    else if (call.method.equals("clearNotificationsWithProperties")) {
                        // Seems to be no way to find the notifications after they are posted
                        // Unfortunately have to cancel everything
                        NotificationManager nm = (NotificationManager)getSystemService(Context.NOTIFICATION_SERVICE);
                        nm.cancelAll();
                        result.success(null);
                    }
                    else {
                        result.notImplemented();
                    }
                }
        );
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CLIPBOARD_CHANNEL).setMethodCallHandler(
                (call, result) -> {
                    try {
                        if (call.method.equals("doesClipboardContainImage")) {
                            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                            ClipData primaryClip = cm.getPrimaryClip();
                            if (primaryClip != null) {
                                ClipData.Item item = primaryClip.getItemAt(0);
                                if (item.getUri() != null) {
                                    String[] parts = item.getUri().toString().split("\\.");
                                    String ext = parts[parts.length - 1];
                                    result.success(ext.equals("jpg") || ext.equals("jpeg") || ext.equals("png") || ext.equals("gif"));
                                    return;
                                }
                            }
                            result.success(null);
                        } else if (call.method.equals("getClipboardImage")) {
                            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
                            ClipData primaryClip = cm.getPrimaryClip();
                            if (primaryClip != null) {
                                ClipData.Item item = primaryClip.getItemAt(0);
                                if (item.getUri() != null) {
                                    try {
                                        InputStream stream = getContentResolver().openInputStream(item.getUri());
                                        byte[] data = new byte[stream.available()];
                                        stream.read(data);
                                        result.success(data);
                                    } catch (IOException e) {
                                        result.error("FILE_ERROR", "Could not open file for reading", null);
                                    }
                                    return;
                                }
                            }
                            result.success(null);
                        } else {
                            result.notImplemented();
                        }
                    }
                    catch (Exception e) {
                        result.error("JAVA_EXCEPTION", e.getMessage(), null);
                    }
                }
        );
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), AUDIO_CHANNEL).setMethodCallHandler(
                (call, result) -> {
                    try {
                        if (call.method.equals("areHeadphonesPluggedIn")) {
                            AudioManager audioManager = (AudioManager)getSystemService(Context.AUDIO_SERVICE);
                            result.success(Arrays.stream(audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)).anyMatch((device) -> {
                                switch (device.getType()) {
                                    case AudioDeviceInfo.TYPE_WIRED_HEADSET:
                                    case AudioDeviceInfo.TYPE_WIRED_HEADPHONES:
                                    case AudioDeviceInfo.TYPE_BLUETOOTH_A2DP:
                                    case AudioDeviceInfo.TYPE_BLUETOOTH_SCO:
                                        return true;
                                }
                                return false;
                            }));
                        } else {
                            result.notImplemented();
                        }
                    }
                    catch (Exception e) {
                        result.error("JAVA_EXCEPTION", e.getMessage(), null);
                    }
                }
        );
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), USER_AGENT_CHANNEL).setMethodCallHandler(
                (call, result) -> {
                    try {
                        if (call.method.equals("getDefaultUserAgent")) {
                            result.success(WebSettings.getDefaultUserAgent(getApplicationContext()));
                        } else {
                            result.notImplemented();
                        }
                    }
                    catch (Exception e) {
                        result.error("JAVA_EXCEPTION", e.getMessage(), null);
                    }
                }
        );
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), LAUNCH_URL_CHANNEL).setMethodCallHandler(
                (call, result) -> {
                    if (call.method.equals("launchUrl")) {
                        String url = call.argument("url");
                        // Force an actual external app, not just redirecting back to us
                        ComponentName[] excludedComponentNames = {new ComponentName("com.moffatman.chan", "MainActivity")};
                        Intent launchIntent =
                                new Intent(Intent.ACTION_VIEW)
                                        .setData(Uri.parse(url))
                                        .putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS, excludedComponentNames)
                                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        try {
                            startActivity(launchIntent);
                        } catch (ActivityNotFoundException e) {
                            result.success(false);
                        }

                        result.success(true);
                    }
                    else {
                        result.notImplemented();
                    }
                }
        );
    }
}
