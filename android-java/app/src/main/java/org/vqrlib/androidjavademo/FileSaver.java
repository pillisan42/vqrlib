package org.vqrlib.androidjavademo;

import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.media.MediaScannerConnection;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;

/**
 * File helpers: save bytes into a user-visible Downloads folder and copy a
 * picked {@code content://} document into the app cache.
 *
 * <p>API 29+ uses {@link MediaStore} (scoped storage, no runtime permission).
 * API 26–28 writes to the app-specific external directory, which also needs no
 * runtime permission, and media-scans the result.</p>
 */
public final class FileSaver {

    private static final String TAG = "vqrlib-java-demo";
    private static final String SUBDIR = "vqrlib";

    private FileSaver() {}

    /**
     * Saves {@code data} as {@code filename} under Downloads/{@value #SUBDIR}.
     *
     * @return a human-readable location (content URI on API 29+, file path below)
     */
    public static String saveToDownloads(Context context, String filename, String mime, byte[] data)
            throws IOException {
        if (data == null) {
            throw new IOException("no data to save");
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            return saveViaMediaStore(context, filename, mime, data);
        }
        return saveViaFile(context, filename, data);
    }

    private static String saveViaMediaStore(Context context, String filename, String mime, byte[] data)
            throws IOException {
        ContentValues values = new ContentValues();
        values.put(MediaStore.MediaColumns.DISPLAY_NAME, filename);
        values.put(MediaStore.MediaColumns.MIME_TYPE, mime);
        values.put(MediaStore.MediaColumns.RELATIVE_PATH,
                Environment.DIRECTORY_DOWNLOADS + "/" + SUBDIR);
        values.put(MediaStore.MediaColumns.IS_PENDING, 1);

        Uri collection = MediaStore.Downloads.EXTERNAL_CONTENT_URI;
        Uri uri = context.getContentResolver().insert(collection, values);
        if (uri == null) {
            throw new IOException("MediaStore refused to create " + filename);
        }
        try (OutputStream out = context.getContentResolver().openOutputStream(uri, "w")) {
            if (out == null) {
                throw new IOException("could not open output stream for " + uri);
            }
            out.write(data);
            out.flush();
        }
        ContentValues done = new ContentValues();
        done.put(MediaStore.MediaColumns.IS_PENDING, 0);
        context.getContentResolver().update(uri, done, null, null);
        return uri.toString();
    }

    private static String saveViaFile(Context context, String filename, byte[] data) throws IOException {
        File dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS);
        if (dir == null) {
            dir = context.getFilesDir();
        }
        if (!dir.exists() && !dir.mkdirs()) {
            throw new IOException("could not create " + dir.getAbsolutePath());
        }
        File out = uniqueFile(new File(dir, filename));
        try (FileOutputStream fos = new FileOutputStream(out)) {
            fos.write(data);
            fos.getFD().sync();
        }
        try {
            MediaScannerConnection.scanFile(context,
                    new String[]{out.getAbsolutePath()},
                    new String[]{null}, null);
        } catch (Throwable t) {
            Log.w(TAG, "media scan failed", t);
        }
        return out.getAbsolutePath();
    }

    /**
     * Copies a picked document into the cache dir and returns the absolute path
     * (needed because {@code VqrLib.decodeGifFile} takes a filesystem path).
     */
    public static File copyToCache(Context context, Uri uri, String suggestedName) throws IOException {
        String name = sanitize(suggestedName == null || suggestedName.isEmpty() ? "imported.gif" : suggestedName);
        File dst = new File(context.getCacheDir(), name);
        try (InputStream in = context.getContentResolver().openInputStream(uri);
             FileOutputStream out = new FileOutputStream(dst)) {
            if (in == null) {
                throw new IOException("could not open " + uri);
            }
            byte[] buf = new byte[64 * 1024];
            int n;
            long total = 0L;
            while ((n = in.read(buf)) > 0) {
                out.write(buf, 0, n);
                total += n;
                if (total > 64L * 1024 * 1024) {
                    throw new IOException("file too large (>64 MiB)");
                }
            }
            out.flush();
        }
        return dst;
    }

    /** Best-effort display name for a {@code content://} document. */
    public static String displayName(Context context, Uri uri) {
        String name = null;
        try (Cursor c = context.getContentResolver().query(uri,
                new String[]{android.provider.OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst() && !c.isNull(0)) {
                name = c.getString(0);
            }
        } catch (Throwable t) {
            Log.w(TAG, "display name lookup failed", t);
        }
        return name != null ? name : uri.getLastPathSegment();
    }

    private static File uniqueFile(File file) {
        if (!file.exists()) {
            return file;
        }
        String base = file.getName();
        int dot = base.lastIndexOf('.');
        String stem = dot > 0 ? base.substring(0, dot) : base;
        String ext = dot > 0 ? base.substring(dot) : "";
        for (int i = 1; i < 1000; i++) {
            File candidate = new File(file.getParentFile(), stem + "-" + i + ext);
            if (!candidate.exists()) {
                return candidate;
            }
        }
        return file;
    }

    private static String sanitize(String name) {
        String cleaned = name.replaceAll("[^A-Za-z0-9_.-]", "_");
        return cleaned.isEmpty() ? "file.bin" : cleaned;
    }
}
