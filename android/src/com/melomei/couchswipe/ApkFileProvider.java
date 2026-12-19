package com.melomei.couchswipe;

import android.content.*;
import android.database.*;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import java.io.*;
import java.util.ArrayList;

public final class ApkFileProvider extends ContentProvider {
    static final String MIME = "application/vnd.android.package-archive";
    private static final String PATH = "update/CouchSwipe-update.apk";
    static final Uri URI = Uri.parse("content://com.melomei.couchswipe.apkprovider/" + PATH);

    static File apk(Context context) { return new File(context.getCacheDir(), PATH); }

    private File resolve(Uri uri) {
        if (!URI.equals(uri)) throw new SecurityException("Unknown update URI");
        return apk(getContext());
    }

    @Override public boolean onCreate() { return true; }
    @Override public String getType(Uri uri) { resolve(uri); return MIME; }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) throw new SecurityException("Read only");
        return ParcelFileDescriptor.open(resolve(uri), ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override public Cursor query(Uri uri, String[] projection, String sel, String[] selArgs, String sort) {
        File file = resolve(uri);
        if (projection == null) projection = new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        var cols = new ArrayList<String>(2);
        var vals = new ArrayList<>(2);
        for (String col : projection) {
            if (OpenableColumns.DISPLAY_NAME.equals(col)) vals.add(file.getName());
            else if (OpenableColumns.SIZE.equals(col)) vals.add(file.length());
            else continue;
            cols.add(col);
        }
        var cursor = new MatrixCursor(cols.toArray(new String[0]), 1);
        if (file.isFile()) cursor.addRow(vals);
        return cursor;
    }

    @Override public Uri insert(Uri u, ContentValues v) { throw new UnsupportedOperationException(); }
    @Override public int delete(Uri u, String w, String[] a) { throw new UnsupportedOperationException(); }
    @Override public int update(Uri u, ContentValues v, String w, String[] a) { throw new UnsupportedOperationException(); }
}
