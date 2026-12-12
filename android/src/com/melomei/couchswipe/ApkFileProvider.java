package com.melomei.couchswipe;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;

import java.io.File;
import java.io.FileNotFoundException;
import java.util.ArrayList;
import java.util.List;

public final class ApkFileProvider extends ContentProvider {
    static final String MIME = "application/vnd.android.package-archive";
    private static final String PATH = "update/CouchSwipe-update.apk";
    static final Uri URI = Uri.parse("content://com.melomei.couchswipe.apkprovider/" + PATH);

    static File apk(Context context) {
        return new File(context.getCacheDir(), PATH);
    }

    private File resolve(Uri uri) {
        if (!URI.equals(uri)) throw new SecurityException("Unknown update URI");
        return apk(getContext());
    }

    @Override public boolean onCreate() { return true; }

    @Override public String getType(Uri uri) {
        resolve(uri);
        return MIME;
    }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) throw new SecurityException("Read only");
        return ParcelFileDescriptor.open(resolve(uri), ParcelFileDescriptor.MODE_READ_ONLY);
    }

    @Override public Cursor query(Uri uri, String[] projection, String selection,
                                  String[] selectionArgs, String sortOrder) {
        File file = resolve(uri);
        if (projection == null) projection = new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE};
        List<String> columns = new ArrayList<>();
        List<Object> values = new ArrayList<>();
        for (String column : projection) {
            if (OpenableColumns.DISPLAY_NAME.equals(column)) values.add(file.getName());
            else if (OpenableColumns.SIZE.equals(column)) values.add(file.length());
            else continue;
            columns.add(column);
        }
        MatrixCursor cursor = new MatrixCursor(columns.toArray(new String[0]), 1);
        if (file.isFile()) cursor.addRow(values);
        return cursor;
    }

    @Override public Uri insert(Uri uri, ContentValues values) { throw new UnsupportedOperationException(); }
    @Override public int delete(Uri uri, String where, String[] args) { throw new UnsupportedOperationException(); }
    @Override public int update(Uri uri, ContentValues values, String where, String[] args) {
        throw new UnsupportedOperationException();
    }
}
