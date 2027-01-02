package com.melomei.couchswipe;

import android.Manifest;
import android.animation.ValueAnimator;
import android.app.Activity;
import android.content.*;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.*;
import android.hardware.camera2.*;
import android.hardware.camera2.params.MeteringRectangle;
import android.hardware.display.DisplayManager;
import android.media.*;
import android.os.*;
import android.util.*;
import android.view.*;
import android.widget.FrameLayout;
import com.google.zxing.*;
import com.google.zxing.common.*;
import com.google.zxing.qrcode.QRCodeReader;
import java.nio.ByteBuffer;
import java.util.*;

/** Camera2 + ZXing QR scanner with rotation-accurate preview, centered dark-room metering, and pinch zoom. */
public final class QrScannerActivity extends Activity implements TextureView.SurfaceTextureListener {
    static final String EXTRA_PAIR_CANDIDATE = "pair_candidate", EXTRA_ERROR_REASON = "error_reason", EXTRA_ERROR_MESSAGE = "error_message";
    private static final String TAG = "CouchSwipeQr";
    private static final float MAX_USABLE_ZOOM = 6.0f;
    private static final Map<DecodeHintType, Object> HINTS = Collections.singletonMap(DecodeHintType.TRY_HARDER, Boolean.TRUE);

    private final Handler uiHandler = new Handler(Looper.getMainLooper());
    private TextureView textureView;
    private OverlayView overlayView;
    private View closeButton;
    private ScaleGestureDetector scaleDetector;
    private DisplayManager displayManager;
    private DisplayManager.DisplayListener displayListener;
    private Object backCallback;
    private CameraSession activeSession;
    private int insetLeft, insetTop, insetBottom;
    private volatile float pinchZoom = 1.0f, pinchMaxZoom = 1.0f;
    private volatile boolean finished;
    private volatile long warnUntilMs;
    private long lastWarnAt;
    private String lastInvalid = "";

    @Override @SuppressWarnings("deprecation")
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Window w = getWindow();
        w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            w.setDecorFitsSystemWindows(false);
        } else {
            w.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        }

        var root = new FrameLayout(this);
        root.setBackgroundColor(getColor(R.color.bg_dark));
        root.addView(textureView = new TextureView(this), new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        overlayView = new OverlayView(this);
        overlayView.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        root.addView(overlayView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        closeButton = new View(this);
        closeButton.setContentDescription("关闭");
        closeButton.setOnClickListener(v -> finishWith(activeSession, null, null, null));
        var closeParams = new FrameLayout.LayoutParams(dp(48), dp(48), Gravity.TOP | Gravity.LEFT);
        closeParams.setMargins(dp(13), dp(11), 0, 0);
        root.addView(closeButton, closeParams);

        root.setOnApplyWindowInsetsListener((v, in) -> {
            if (Build.VERSION.SDK_INT >= 30) {
                Insets bars = in.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                insetLeft = bars.left;
                insetTop = bars.top;
                insetBottom = bars.bottom;
            } else {
                insetLeft = in.getSystemWindowInsetLeft();
                insetTop = in.getSystemWindowInsetTop();
                insetBottom = in.getSystemWindowInsetBottom();
            }
            var lp = (FrameLayout.LayoutParams) closeButton.getLayoutParams();
            int ml = insetLeft + dp(13), mt = insetTop + dp(11);
            if (lp.leftMargin != ml || lp.topMargin != mt) {
                lp.setMargins(ml, mt, 0, 0);
                closeButton.setLayoutParams(lp);
            }
            overlayView.invalidate();
            return in;
        });

        scaleDetector = new ScaleGestureDetector(this, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScale(ScaleGestureDetector detector) {
                float max = pinchMaxZoom;
                if (max <= 1.0f) return false;
                float next = Math.max(1.0f, Math.min(max, pinchZoom * detector.getScaleFactor()));
                if (Math.abs(next - pinchZoom) >= 0.01f) {
                    pinchZoom = next;
                    CameraSession s = activeSession;
                    if (s != null) s.requestZoom(next, textureView.getWidth(), textureView.getHeight(), getDisplayRotation());
                }
                return true;
            }
        });

        setContentView(root);
        displayManager = getSystemService(DisplayManager.class);
        backCallback = MainActivity.bindBack(this, this::handleBack);
    }

    @Override @SuppressWarnings("deprecation")
    public void onBackPressed() { handleBack(); }

    private void handleBack() { finishWith(activeSession, null, null, null); }

    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }
    private float sp(float v) { return TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, v, getResources().getDisplayMetrics()); }

    @SuppressWarnings("deprecation")
    private int getDisplayRotation() {
        Display d = Build.VERSION.SDK_INT >= 30 ? getDisplay() : getWindowManager().getDefaultDisplay();
        return d != null ? d.getRotation() : Surface.ROTATION_0;
    }

    private void finishWith(CameraSession owner, String pairJson, String errReason, String errMsg) {
        runOnUiThread(() -> {
            if (finished || owner != activeSession || isFinishing() || isDestroyed()) return;
            finished = true;
            if (pairJson != null) MainActivity.hapticConfirm(this);
            Intent data = pairJson != null ? new Intent().putExtra(EXTRA_PAIR_CANDIDATE, pairJson)
                    : errReason != null ? new Intent().putExtra(EXTRA_ERROR_REASON, errReason).putExtra(EXTRA_ERROR_MESSAGE, errMsg)
                    : null;
            setResult(pairJson != null ? RESULT_OK : RESULT_CANCELED, data);
            finish();
        });
    }

    @Override protected void onResume() {
        super.onResume();
        if (finished) return;
        CameraSession session = new CameraSession();
        activeSession = session;
        pinchZoom = 1.0f;
        pinchMaxZoom = 1.0f;
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            session.closeAsync();
            finishWith(session, null, "permission_denied", "需要相机权限才能扫码配对");
            return;
        }
        if (displayManager != null && displayListener == null) {
            displayListener = new DisplayManager.DisplayListener() {
                @Override public void onDisplayAdded(int displayId) {}
                @Override public void onDisplayRemoved(int displayId) {}
                @Override public void onDisplayChanged(int displayId) { syncViewportTransform(); }
            };
            displayManager.registerDisplayListener(displayListener, uiHandler);
        }
        overlayView.invalidate();
        textureView.setSurfaceTextureListener(this);
        if (textureView.isAvailable()) {
            onSurfaceTextureAvailable(textureView.getSurfaceTexture(), textureView.getWidth(), textureView.getHeight());
        }
    }

    @Override protected void onPause() {
        textureView.setSurfaceTextureListener(null);
        if (displayManager != null && displayListener != null) {
            displayManager.unregisterDisplayListener(displayListener);
            displayListener = null;
        }
        CameraSession session = activeSession;
        activeSession = null;
        if (session != null) session.closeAsync();
        overlayView.invalidate();
        super.onPause();
    }

    @Override public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        syncViewportTransform();
    }

    private void syncViewportTransform() {
        CameraSession s = activeSession;
        if (s == null || textureView == null) return;
        int w = textureView.getWidth(), h = textureView.getHeight(), rot = getDisplayRotation();
        if (w > 0 && h > 0) s.onViewportChanged(w, h, rot);
    }

    @Override protected void onDestroy() {
        CameraSession session = activeSession;
        activeSession = null;
        if (session != null) session.closeAsync();
        MainActivity.unbindBack(this, backCallback);
        backCallback = null;
        super.onDestroy();
    }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture st, int w, int h) {
        CameraSession s = activeSession;
        if (s != null) s.start(st, w, h, getDisplayRotation());
    }

    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture st, int w, int h) {
        CameraSession s = activeSession;
        if (s != null) s.onViewportChanged(w, h, getDisplayRotation());
    }

    @Override public void onSurfaceTextureUpdated(SurfaceTexture st) {}

    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture st) {
        CameraSession s = activeSession;
        if (!finished && s != null) {
            finishWith(s, null, "camera_error", "相机预览已中断，请重试或手动粘贴");
        }
        return true;
    }

    private static Size chooseSize(Size[] sizes) {
        Size best = sizes[0];
        int bestScore = Integer.MAX_VALUE;
        for (Size s : sizes) {
            int w = s.getWidth(), h = s.getHeight();
            int score = Math.abs(w * h - 921600) + (w < 640 || h < 480 ? 1_000_000 : 0);
            if (w <= 1920 && h <= 1440 && score < bestScore) { best = s; bestScore = score; }
        }
        return best;
    }

    private final class CameraSession {
        private final HandlerThread thread;
        private final Handler handler;
        private final QRCodeReader qrReader = new QRCodeReader();
        private CameraDevice camera;
        private CameraCaptureSession captureSession;
        private CaptureRequest.Builder requestBuilder;
        private ImageReader imageReader;
        private Surface previewSurface;
        private Size previewSize;
        private Rect sensorRect;
        private byte[] roiBuffer;
        private int sensorOrientation = 90, lensFacing = CameraCharacteristics.LENS_FACING_BACK;
        private int maxRegionsAe, maxRegionsAf;
        private int lastViewW, lastViewH, lastRotation;
        private float maxZoom = 1.0f, currentZoom = 1.0f;
        private long lastAnalyzeAt, lastZoomAt;
        private boolean opening, closed;

        CameraSession() {
            thread = new HandlerThread("CouchSwipeQr");
            thread.start();
            handler = new Handler(thread.getLooper());
        }

        void start(SurfaceTexture tex, int viewW, int viewH, int rotation) {
            handler.post(() -> openCamera(tex, viewW, viewH, rotation));
        }

        void onViewportChanged(int viewW, int viewH, int rotation) {
            handler.post(() -> {
                if (closed || finished) return;
                lastViewW = viewW;
                lastViewH = viewH;
                lastRotation = rotation;
                applyTransformOnThread(viewW, viewH, rotation);
                if (requestBuilder != null && captureSession != null) {
                    applyZoomAndMetering(requestBuilder, currentZoom, viewW, viewH, rotation);
                    try { captureSession.setRepeatingRequest(requestBuilder.build(), null, handler); }
                    catch (CameraAccessException | RuntimeException ignored) {}
                }
            });
        }

        void requestZoom(float zoom, int viewW, int viewH, int rotation) {
            handler.post(() -> {
                if (closed || finished || requestBuilder == null || captureSession == null) return;
                currentZoom = Math.max(1.0f, Math.min(maxZoom, zoom));
                long now = SystemClock.elapsedRealtime();
                if (now - lastZoomAt < 24L && currentZoom > 1.01f && currentZoom < maxZoom - 0.01f) return;
                lastZoomAt = now;
                applyZoomAndMetering(requestBuilder, currentZoom, viewW, viewH, rotation);
                try { captureSession.setRepeatingRequest(requestBuilder.build(), null, handler); }
                catch (CameraAccessException | RuntimeException ignored) {}
            });
        }

        void closeAsync() {
            handler.post(this::closeOnThread);
        }

        private void closeOnThread() {
            closed = true;
            requestBuilder = null;
            if (captureSession != null) {
                try { captureSession.close(); } catch (RuntimeException ignored) {}
                captureSession = null;
            }
            if (camera != null) {
                try { camera.close(); } catch (RuntimeException ignored) {}
                camera = null;
            }
            if (imageReader != null) {
                try {
                    imageReader.setOnImageAvailableListener(null, null);
                    imageReader.close();
                } catch (RuntimeException ignored) {}
                imageReader = null;
            }
            if (previewSurface != null) {
                try { previewSurface.release(); } catch (RuntimeException ignored) {}
                previewSurface = null;
            }
            if (!opening) thread.quitSafely();
        }

        private void failAndClose(String reason, String message) {
            opening = false;
            boolean notify = !closed;
            closeOnThread();
            if (notify) finishWith(this, null, reason, message);
        }

        private void openCamera(SurfaceTexture tex, int viewW, int viewH, int rotation) {
            if (closed || finished || imageReader != null || tex == null) return;
            lastViewW = viewW;
            lastViewH = viewH;
            lastRotation = rotation;
            CameraManager cm = getSystemService(CameraManager.class);
            if (cm == null) {
                failAndClose("camera_unavailable", "设备不支持相机服务，请改用手动粘贴");
                return;
            }
            try {
                String camId = null;
                CameraCharacteristics picked = null;
                for (String id : cm.getCameraIdList()) {
                    var c = cm.getCameraCharacteristics(id);
                    if (c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) == null) continue;
                    Integer facing = c.get(CameraCharacteristics.LENS_FACING);
                    if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) {
                        camId = id;
                        picked = c;
                        break;
                    }
                    if (camId == null) {
                        camId = id;
                        picked = c;
                    }
                }
                var map = picked == null ? null : picked.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
                Size[] yuv = map == null ? null : map.getOutputSizes(ImageFormat.YUV_420_888);
                Size[] prev = map == null ? null : map.getOutputSizes(SurfaceTexture.class);
                if (yuv == null || yuv.length == 0 || prev == null || prev.length == 0) {
                    failAndClose("camera_unavailable", "未找到可用的后置摄像头，请改用手动粘贴");
                    return;
                }
                Integer orient = picked.get(CameraCharacteristics.SENSOR_ORIENTATION);
                sensorOrientation = orient != null ? orient : 90;
                Integer facing = picked.get(CameraCharacteristics.LENS_FACING);
                lensFacing = facing != null ? facing : CameraCharacteristics.LENS_FACING_BACK;
                sensorRect = picked.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
                Integer aeMax = picked.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AE);
                Integer afMax = picked.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AF);
                maxRegionsAe = aeMax != null ? aeMax : 0;
                maxRegionsAf = afMax != null ? afMax : 0;
                Float rawMaxZoom = picked.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM);
                maxZoom = rawMaxZoom != null && rawMaxZoom > 1.0f ? Math.min(rawMaxZoom, MAX_USABLE_ZOOM) : 1.0f;
                pinchMaxZoom = maxZoom;

                var afs = new HashSet<Integer>();
                int[] modes = picked.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES);
                if (modes != null) for (int m : modes) afs.add(m);
                int afMode = afs.contains(CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE) ? CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                        : afs.contains(CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO) ? CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO
                        : afs.contains(CameraMetadata.CONTROL_AF_MODE_AUTO) ? CameraMetadata.CONTROL_AF_MODE_AUTO : -1;

                Size analysis = chooseSize(yuv);
                previewSize = chooseSize(prev);
                imageReader = ImageReader.newInstance(analysis.getWidth(), analysis.getHeight(), ImageFormat.YUV_420_888, 2);
                imageReader.setOnImageAvailableListener(this::onFrame, handler);
                applyTransformOnThread(viewW, viewH, rotation);
                tex.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
                previewSurface = new Surface(tex);
                if (closed || finished) {
                    closeOnThread();
                    return;
                }
                opening = true;
                cm.openCamera(camId, new CameraDevice.StateCallback() {
                    @Override public void onOpened(CameraDevice dev) {
                        opening = false;
                        if (closed || finished || activeSession != CameraSession.this) {
                            try { dev.close(); } catch (RuntimeException ignored) {}
                            closeOnThread();
                            return;
                        }
                        camera = dev;
                        startPreview(dev, afMode);
                    }
                    @Override public void onDisconnected(CameraDevice dev) {
                        try { dev.close(); } catch (RuntimeException ignored) {}
                        if (camera == dev) camera = null;
                        failAndClose("camera_error", "相机连接已断开，请重试或手动粘贴");
                    }
                    @Override public void onError(CameraDevice dev, int err) {
                        try { dev.close(); } catch (RuntimeException ignored) {}
                        if (camera == dev) camera = null;
                        failAndClose("camera_error", "相机启动失败，请重试或手动粘贴");
                    }
                }, handler);
            } catch (SecurityException se) {
                failAndClose("permission_denied", "相机权限不足，请在系统设置中开启");
            } catch (CameraAccessException | RuntimeException e) {
                Log.w(TAG, "Camera open failed: " + e.getMessage());
                failAndClose("camera_error", "无法打开相机，请改用手动粘贴");
            }
        }

        @SuppressWarnings("deprecation")
        private void startPreview(CameraDevice dev, int afMode) {
            if (closed || finished || previewSurface == null || imageReader == null) return;
            try {
                var req = dev.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                req.addTarget(previewSurface);
                req.addTarget(imageReader.getSurface());
                if (afMode >= 0) req.set(CaptureRequest.CONTROL_AF_MODE, afMode);
                req.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON);
                req.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_AUTO);
                applyZoomAndMetering(req, currentZoom, lastViewW, lastViewH, lastRotation);
                requestBuilder = req;
                dev.createCaptureSession(Arrays.asList(previewSurface, imageReader.getSurface()),
                        new CameraCaptureSession.StateCallback() {
                            @Override public void onConfigured(CameraCaptureSession s) {
                                if (closed || finished || camera != dev || requestBuilder == null) {
                                    try { s.close(); } catch (RuntimeException ignored) {}
                                    return;
                                }
                                captureSession = s;
                                try {
                                    s.setRepeatingRequest(requestBuilder.build(), null, handler);
                                } catch (CameraAccessException | RuntimeException e) {
                                    failAndClose("camera_error", "无法启动相机预览，请重试或手动粘贴");
                                }
                            }
                            @Override public void onConfigureFailed(CameraCaptureSession s) {
                                try { s.close(); } catch (RuntimeException ignored) {}
                                failAndClose("camera_error", "相机预览初始化失败，请重试或手动粘贴");
                            }
                        }, handler);
            } catch (CameraAccessException | RuntimeException e) {
                failAndClose("camera_error", "无法创建相机预览，请重试或手动粘贴");
            }
        }

        private void applyZoomAndMetering(CaptureRequest.Builder req, float zoom, int viewW, int viewH, int rotation) {
            if (sensorRect == null || sensorRect.width() < 4 || sensorRect.height() < 4) return;
            float z = Math.max(1.0f, Math.min(maxZoom, zoom));
            int cropW = Math.max(2, Math.round(sensorRect.width() / z));
            int cropH = Math.max(2, Math.round(sensorRect.height() / z));
            int cropL = sensorRect.left + (sensorRect.width() - cropW) / 2;
            int cropT = sensorRect.top + (sensorRect.height() - cropH) / 2;
            var crop = new Rect(cropL, cropT, cropL + cropW, cropT + cropH);
            if (maxZoom > 1.0f) req.set(CaptureRequest.SCALER_CROP_REGION, crop);

            if (maxRegionsAe <= 0 && maxRegionsAf <= 0) return;
            float sx = 0f, sy = 0f;
            if (viewW > 0 && viewH > 0 && previewSize != null) {
                int rotDeg = rotation * 90;
                int sensorToView = lensFacing == CameraCharacteristics.LENS_FACING_FRONT
                        ? (sensorOrientation + rotDeg) % 360
                        : (sensorOrientation - rotDeg + 360) % 360;
                boolean swap = (sensorToView % 180) != 0;
                float upW = swap ? previewSize.getHeight() : previewSize.getWidth();
                float upH = swap ? previewSize.getWidth() : previewSize.getHeight();
                float scale = Math.max(viewW / upW, viewH / upH);
                float ux = 0f;
                float uy = (-0.05f * viewH) / (upH * scale);
                if (lensFacing == CameraCharacteristics.LENS_FACING_FRONT) ux = -ux;
                switch (sensorToView) {
                    case 90:  sx = uy;  sy = -ux; break;
                    case 180: sx = -ux; sy = -uy; break;
                    case 270: sx = -uy; sy = ux;  break;
                    default:  sx = ux;  sy = uy;  break;
                }
            }
            int mcx = crop.centerX() + Math.round(sx * crop.width());
            int mcy = crop.centerY() + Math.round(sy * crop.height());
            int half = Math.max(16, Math.min(crop.width(), crop.height()) * 16 / 100);
            int ml = Math.max(crop.left, Math.min(crop.right - 2, mcx - half));
            int mt = Math.max(crop.top, Math.min(crop.bottom - 2, mcy - half));
            int mr = Math.min(crop.right, Math.max(ml + 1, mcx + half));
            int mb = Math.min(crop.bottom, Math.max(mt + 1, mcy + half));
            var regions = new MeteringRectangle[]{
                    new MeteringRectangle(new Rect(ml, mt, mr, mb), MeteringRectangle.METERING_WEIGHT_MAX)
            };
            if (maxRegionsAe > 0) req.set(CaptureRequest.CONTROL_AE_REGIONS, regions);
            if (maxRegionsAf > 0) req.set(CaptureRequest.CONTROL_AF_REGIONS, regions);
        }

        private void applyTransformOnThread(int viewW, int viewH, int rotation) {
            if (closed || finished || previewSize == null || viewW <= 0 || viewH <= 0) return;
            boolean sensorSwapped = (sensorOrientation % 180) != 0;
            float bufW = sensorSwapped ? previewSize.getHeight() : previewSize.getWidth();
            float bufH = sensorSwapped ? previewSize.getWidth() : previewSize.getHeight();
            var viewRect = new RectF(0f, 0f, viewW, viewH);
            var bufRect = new RectF(0f, 0f, bufW, bufH);
            float cx = viewRect.centerX(), cy = viewRect.centerY();
            bufRect.offset(cx - bufRect.centerX(), cy - bufRect.centerY());

            var m = new Matrix();
            m.setRectToRect(viewRect, bufRect, Matrix.ScaleToFit.FILL);
            if (rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270) {
                float s = Math.max(viewH / bufW, viewW / bufH);
                m.postScale(s, s, cx, cy);
                int deg = 90 * (rotation - 2);
                if (lensFacing == CameraCharacteristics.LENS_FACING_FRONT) deg = -deg;
                m.postRotate(deg, cx, cy);
            } else {
                float s = Math.max(viewW / bufW, viewH / bufH);
                m.postScale(s, s, cx, cy);
                if (rotation == Surface.ROTATION_180) m.postRotate(180f, cx, cy);
            }
            runOnUiThread(() -> {
                if (!closed && !finished && activeSession == this && textureView != null) {
                    textureView.setTransform(m);
                }
            });
        }

        /** Single stride-aware copy of centered square ROI into reused buffer; zero allocation inside ZXing. */
        private void onFrame(ImageReader r) {
            if (closed || finished || r != imageReader) return;
            try (Image img = r.acquireLatestImage()) {
                long now = SystemClock.elapsedRealtime();
                if (img == null || closed || finished || now - lastAnalyzeAt < 80L) return;
                lastAnalyzeAt = now;
                int w = img.getWidth(), h = img.getHeight();
                Image.Plane[] planes = w > 0 && h > 0 ? img.getPlanes() : null;
                if (planes == null || planes.length == 0) return;
                int minDim = Math.min(w, h), side = minDim >= 160 ? (minDim * 6 / 7) & ~1 : minDim;
                int left = (w - side) / 2, top = (h - side) / 2, area = side * side;
                if (roiBuffer == null || roiBuffer.length != area) roiBuffer = new byte[area];
                ByteBuffer buf = planes[0].getBuffer();
                int limit = buf.limit(), rowStride = planes[0].getRowStride(), pixelStride = planes[0].getPixelStride();
                for (int row = 0; row < side; row++) {
                    int srcOff = (top + row) * rowStride + left * pixelStride;
                    if (srcOff + (side - 1) * pixelStride >= limit) break;
                    int dst = row * side;
                    if (pixelStride == 1) {
                        buf.position(srcOff);
                        buf.get(roiBuffer, dst, side);
                    } else {
                        for (int col = 0; col < side; col++) roiBuffer[dst + col] = buf.get(srcOff + col * pixelStride);
                    }
                }
                var src = new PlanarYUVLuminanceSource(roiBuffer, side, side, 0, 0, side, side, false);
                Result res = null;
                for (Binarizer bin : new Binarizer[]{
                        new HybridBinarizer(src),
                        new GlobalHistogramBinarizer(src),
                        new HybridBinarizer(src.invert())}) {
                    try { res = qrReader.decode(new BinaryBitmap(bin), HINTS); break; }
                    catch (ReaderException ignored) {}
                    finally { qrReader.reset(); }
                }
                String text = res == null || res.getText() == null ? "" : res.getText().trim();
                if (text.isEmpty()) return;
                PairingPayload payload = PairingPayload.parse(text);
                if (payload != null) {
                    finishWith(this, payload.toJson(), null, null);
                } else if (now - lastWarnAt >= 1500L || !text.equals(lastInvalid)) {
                    lastWarnAt = now;
                    lastInvalid = text;
                    warnUntilMs = now + 1800L;
                    overlayView.postInvalidate();
                }
            } catch (Throwable t) {
                Log.w(TAG, "Frame error: " + t.getClass().getSimpleName());
            }
        }
    }

    private final class OverlayView extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path cutout = new Path();
        private final RectF box = new RectF(), rect = new RectF(), closeRect = new RectF();
        private final float r24 = dp(24), inset = dp(18), closeSize = dp(42);

        OverlayView(Context ctx) {
            super(ctx);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setTextAlign(Paint.Align.CENTER);
        }

        @Override public boolean onTouchEvent(MotionEvent e) {
            if (scaleDetector != null) scaleDetector.onTouchEvent(e);
            return true;
        }

        private void drawBox(Canvas c, RectF r, float rad, int fillCol, int strokeCol, int strokeW) {
            if (fillCol != 0) {
                paint.setStyle(Paint.Style.FILL);
                paint.setColor(fillCol);
                c.drawRoundRect(r, rad, rad, paint);
            }
            paint.setStyle(Paint.Style.STROKE);
            paint.setColor(strokeCol);
            paint.setStrokeWidth(strokeW);
            c.drawRoundRect(r, rad, rad, paint);
        }

        @Override protected void onDraw(Canvas c) {
            int w = getWidth(), h = getHeight();
            if (w <= 0 || h <= 0) return;
            float side = Math.max(dp(216), Math.min(dp(276), Math.min(w, h) * 0.66f));
            box.set((w - side) / 2f, h * 0.45f - side / 2f, (w + side) / 2f, h * 0.45f + side / 2f);
            cutout.rewind();
            cutout.addRoundRect(box, r24, r24, Path.Direction.CW);
            c.save();
            c.clipOutPath(cutout);
            c.drawColor(0xA80A0A0D);
            c.restore();
            drawBox(c, box, r24, 0, 0x24FFFFFF, dp(1));
            c.save();
            float gap = r24 * 2f, pad = dp(4);
            c.clipOutRect(box.left + gap, box.top - pad, box.right - gap, box.bottom + pad);
            c.clipOutRect(box.left - pad, box.top + gap, box.right + pad, box.bottom - gap);
            drawBox(c, box, r24, 0, 0xEFF2F1EE, dp(3));
            c.restore();
            float cl = insetLeft + dp(16), ct = insetTop + dp(14), cr = closeSize * 0.19f;
            closeRect.set(cl, ct, cl + closeSize, ct + closeSize);
            drawBox(c, closeRect, closeSize / 2f, 0x8818181C, 0x26FFFFFF, dp(1));
            float ccx = closeRect.centerX(), ccy = closeRect.centerY();
            paint.setColor(0xFFF2F1EE);
            paint.setStrokeWidth(dp(2));
            c.drawLine(ccx - cr, ccy - cr, ccx + cr, ccy + cr, paint);
            c.drawLine(ccx + cr, ccy - cr, ccx - cr, ccy + cr, paint);
            boolean anim = ValueAnimator.areAnimatorsEnabled() && activeSession != null;
            float frac = anim ? 0.12f + 0.76f * (float) ((1.0 - Math.cos(Math.PI * (SystemClock.uptimeMillis() % 4800L) / 2400.0)) * 0.5) : 0.5f;
            paint.setColor(0xCCFF9254);
            c.drawLine(box.left + inset, box.top + box.height() * frac, box.right - inset, box.top + box.height() * frac, paint);
            float cx = w / 2f, baseY = h - insetBottom - dp(44);
            paint.setStyle(Paint.Style.FILL);
            paint.setColor(0xE8F2F1EE);
            paint.setTextSize(sp(14f));
            c.drawText("对准 Mac「躺刷」窗口里的配对二维码", cx, baseY, paint);
            long remain = warnUntilMs - SystemClock.elapsedRealtime();
            if (remain > 0) {
                String warn = "这不是「躺刷」配对二维码";
                paint.setTextSize(sp(13f));
                float hw = paint.measureText(warn) / 2f + dp(14), cy = baseY - dp(38), hh = dp(15);
                rect.set(cx - hw, cy - hh, cx + hw, cy + hh);
                drawBox(c, rect, hh, 0xE0232328, 0x45F5B544, dp(1));
                paint.setStyle(Paint.Style.FILL);
                paint.setColor(0xFFF5B544);
                c.drawText(warn, cx, cy - (paint.ascent() + paint.descent()) / 2f, paint);
                if (!anim) postInvalidateDelayed(remain + 16L);
            }
            if (anim) postInvalidateOnAnimation();
        }
    }
}
