package com.melomei.couchswipe;

import android.Manifest;
import android.animation.ValueAnimator;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.graphics.Insets;
import android.graphics.LinearGradient;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RectF;
import android.graphics.Shader;
import android.graphics.SurfaceTexture;
import android.graphics.drawable.GradientDrawable;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CameraMetadata;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.Image;
import android.media.ImageReader;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.util.Size;
import android.util.TypedValue;
import android.view.Display;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.view.animation.AccelerateDecelerateInterpolator;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.Binarizer;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.LuminanceSource;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.Result;
import com.google.zxing.common.GlobalHistogramBinarizer;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;

import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.Collections;
import java.util.EnumMap;
import java.util.Map;

/**
 * Native Camera2 + zxing-core QR scanner tuned for reading Mac pairing QR codes off bright screens.
 */
public final class QrScannerActivity extends Activity {

    static final String EXTRA_RAW_RESULT = "raw_result";
    static final String EXTRA_ERROR_REASON = "error_reason";
    static final String EXTRA_ERROR_MESSAGE = "error_message";

    private static final String TAG = "CouchSwipeQr";
    private static final long ANALYZE_INTERVAL_MS = 120L;
    private static final long INVALID_QR_COOLDOWN_MS = 1500L;
    private static final long WARNING_DISPLAY_MS = 1800L;

    private final Object cameraLock = new Object();
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final QRCodeReader qrReader = new QRCodeReader();
    private final Map<DecodeHintType, Object> decodeHints = buildDecodeHints();

    private TextureView textureView;
    private ScannerOverlayView overlayView;
    private FrameLayout hudLayer;
    private TextView warningView;

    private HandlerThread cameraThread;
    private Handler cameraHandler;
    private CameraDevice cameraDevice;
    private CameraCaptureSession captureSession;
    private ImageReader imageReader;
    private Surface previewSurface;

    private Size previewSize;
    private Size analysisSize;
    private int sensorOrientation = 90;
    private String selectedCameraId;
    private int selectedAfMode = -1;

    private byte[] yBuffer;
    private long lastAnalyzeAtMs = 0L;
    private long lastInvalidWarnAtMs = 0L;
    private String lastInvalidContent = "";

    private volatile boolean closing = false;
    private volatile boolean resultDelivered = false;
    private Object backInvokedCallback;

    private final Runnable hideWarningRunnable = () -> {
        if (warningView != null) {
            warningView.animate().alpha(0f).setDuration(180L).withEndAction(() -> {
                if (warningView != null && warningView.getAlpha() <= 0.01f) {
                    warningView.setVisibility(View.INVISIBLE);
                }
            }).start();
        }
    };

    private static Map<DecodeHintType, Object> buildDecodeHints() {
        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        hints.put(DecodeHintType.CHARACTER_SET, "UTF-8");
        hints.put(DecodeHintType.POSSIBLE_FORMATS, Collections.singletonList(BarcodeFormat.QR_CODE));
        return Collections.unmodifiableMap(hints);
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            finishWithError("permission_denied", "需要相机权限才能扫码配对");
            return;
        }

        configureWindow();
        buildUi();
        registerBackHandler();
    }

    private void configureWindow() {
        Window window = getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false);
            WindowInsetsController controller = window.getInsetsController();
            if (controller != null) {
                int lightBars = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                controller.setSystemBarsAppearance(0, lightBars);
            }
        } else {
            @SuppressWarnings("deprecation")
            int flags = View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                    | View.SYSTEM_UI_FLAG_LAYOUT_STABLE;
            window.getDecorView().setSystemUiVisibility(flags);
        }
    }

    private void buildUi() {
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF0F0F12);

        textureView = new TextureView(this);
        root.addView(textureView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        overlayView = new ScannerOverlayView(this);
        root.addView(overlayView, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        hudLayer = new FrameLayout(this);
        applyHudInsets(hudLayer);

        CloseButtonView closeButton = new CloseButtonView(this);
        closeButton.setContentDescription("关闭");
        closeButton.setOnClickListener(v -> cancelScan());
        int closeSize = dp(42);
        FrameLayout.LayoutParams closeLp = new FrameLayout.LayoutParams(closeSize, closeSize);
        closeLp.gravity = Gravity.TOP | Gravity.START;
        closeLp.setMargins(dp(16), dp(14), dp(16), dp(16));
        hudLayer.addView(closeButton, closeLp);

        LinearLayout bottomBox = new LinearLayout(this);
        bottomBox.setOrientation(LinearLayout.VERTICAL);
        bottomBox.setGravity(Gravity.CENTER_HORIZONTAL);
        bottomBox.setPadding(dp(24), 0, dp(24), 0);

        warningView = new TextView(this);
        warningView.setText("这不是「躺刷」配对二维码");
        warningView.setTextColor(0xFFF5B544);
        warningView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f);
        warningView.setGravity(Gravity.CENTER);
        warningView.setPadding(dp(14), dp(7), dp(14), dp(7));
        GradientDrawable warnBg = new GradientDrawable();
        warnBg.setColor(0xE0232328);
        warnBg.setCornerRadius(dp(99));
        warnBg.setStroke(dp(1), 0x45F5B544);
        warningView.setBackground(warnBg);
        warningView.setVisibility(View.INVISIBLE);
        warningView.setAlpha(0f);
        bottomBox.addView(warningView, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
        ));

        TextView captionView = new TextView(this);
        captionView.setText("对准 Mac「躺刷」窗口里的配对二维码");
        captionView.setTextColor(0xE8F2F1EE);
        captionView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
        captionView.setGravity(Gravity.CENTER);
        captionView.setShadowLayer(dp(4), 0f, dp(1), 0x99000000);
        LinearLayout.LayoutParams captionLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
        );
        captionLp.topMargin = dp(12);
        bottomBox.addView(captionView, captionLp);

        FrameLayout.LayoutParams bottomLp = new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
        );
        bottomLp.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
        bottomLp.bottomMargin = dp(38);
        hudLayer.addView(bottomBox, bottomLp);

        root.addView(hudLayer, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
        ));

        setContentView(root);
    }

    private void applyHudInsets(View view) {
        if (Build.VERSION.SDK_INT >= 30) {
            view.setOnApplyWindowInsetsListener((v, windowInsets) -> {
                Insets bars = windowInsets.getInsets(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()
                );
                v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
                return WindowInsets.CONSUMED;
            });
        } else {
            @SuppressWarnings("deprecation")
            View.OnApplyWindowInsetsListener legacyListener = (v, windowInsets) -> {
                v.setPadding(
                        windowInsets.getSystemWindowInsetLeft(),
                        windowInsets.getSystemWindowInsetTop(),
                        windowInsets.getSystemWindowInsetRight(),
                        windowInsets.getSystemWindowInsetBottom()
                );
                return windowInsets.consumeSystemWindowInsets();
            };
            view.setOnApplyWindowInsetsListener(legacyListener);
        }
    }

    private void registerBackHandler() {
        if (Build.VERSION.SDK_INT >= 33) {
            OnBackInvokedCallback callback = this::cancelScan;
            backInvokedCallback = callback;
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                    OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                    callback
            );
        }
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        cancelScan();
    }

    private void cancelScan() {
        if (resultDelivered) {
            return;
        }
        setResult(RESULT_CANCELED);
        finish();
    }

    private void finishWithError(String reason, String message) {
        if (resultDelivered) {
            return;
        }
        Intent data = new Intent();
        data.putExtra(EXTRA_ERROR_REASON, reason);
        data.putExtra(EXTRA_ERROR_MESSAGE, message);
        setResult(RESULT_CANCELED, data);
        finish();
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            finishWithError("permission_denied", "需要相机权限才能扫码配对");
            return;
        }
        closing = false;
        overlayView.startScanAnimation();
        startBackgroundThread();
        if (textureView.isAvailable()) {
            openCamera(textureView.getWidth(), textureView.getHeight());
        } else {
            textureView.setSurfaceTextureListener(surfaceTextureListener);
        }
    }

    @Override
    protected void onPause() {
        overlayView.stopScanAnimation();
        mainHandler.removeCallbacks(hideWarningRunnable);
        closeCamera();
        stopBackgroundThread();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacksAndMessages(null);
        closeCamera();
        stopBackgroundThread();
        if (Build.VERSION.SDK_INT >= 33 && backInvokedCallback != null) {
            try {
                getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback(
                        (OnBackInvokedCallback) backInvokedCallback
                );
            } catch (Throwable ignored) {
            }
            backInvokedCallback = null;
        }
        super.onDestroy();
    }

    private final TextureView.SurfaceTextureListener surfaceTextureListener =
            new TextureView.SurfaceTextureListener() {
                @Override
                public void onSurfaceTextureAvailable(SurfaceTexture surface, int width, int height) {
                    openCamera(width, height);
                }

                @Override
                public void onSurfaceTextureSizeChanged(SurfaceTexture surface, int width, int height) {
                    configureTransform(width, height);
                }

                @Override
                public boolean onSurfaceTextureDestroyed(SurfaceTexture surface) {
                    return true;
                }

                @Override
                public void onSurfaceTextureUpdated(SurfaceTexture surface) {
                }
            };

    private void startBackgroundThread() {
        if (cameraThread != null) {
            return;
        }
        cameraThread = new HandlerThread("CouchSwipeQr");
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
    }

    private void stopBackgroundThread() {
        HandlerThread thread = cameraThread;
        cameraThread = null;
        cameraHandler = null;
        if (thread != null) {
            thread.quitSafely();
            try {
                thread.join(500L);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private void openCamera(int viewWidth, int viewHeight) {
        if (closing || resultDelivered || cameraHandler == null) {
            return;
        }
        CameraManager manager = (CameraManager) getSystemService(Context.CAMERA_SERVICE);
        if (manager == null) {
            finishWithError("camera_unavailable", "设备不支持相机服务，请改用手动粘贴");
            return;
        }
        try {
            if (!setupCameraOutputs(manager, viewWidth, viewHeight)) {
                finishWithError("camera_unavailable", "未找到可用的后置摄像头，请改用手动粘贴");
                return;
            }
            configureTransform(viewWidth, viewHeight);
            manager.openCamera(selectedCameraId, stateCallback, cameraHandler);
        } catch (SecurityException se) {
            finishWithError("permission_denied", "相机权限不足，请在系统设置中开启");
        } catch (CameraAccessException | IllegalArgumentException | IllegalStateException e) {
            Log.w(TAG, "Failed to open camera: " + e.getMessage());
            finishWithError("camera_error", "无法打开相机，请改用手动粘贴");
        }
    }

    private boolean setupCameraOutputs(CameraManager manager, int viewWidth, int viewHeight)
            throws CameraAccessException {
        String[] ids = manager.getCameraIdList();
        if (ids == null || ids.length == 0) {
            return false;
        }

        String candidateId = null;
        CameraCharacteristics candidateChars = null;
        for (String id : ids) {
            CameraCharacteristics chars = manager.getCameraCharacteristics(id);
            StreamConfigurationMap map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            if (map == null) {
                continue;
            }
            Integer facing = chars.get(CameraCharacteristics.LENS_FACING);
            if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) {
                candidateId = id;
                candidateChars = chars;
                break;
            }
            if (candidateId == null) {
                candidateId = id;
                candidateChars = chars;
            }
        }
        if (candidateId == null || candidateChars == null) {
            return false;
        }

        StreamConfigurationMap map = candidateChars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        if (map == null) {
            return false;
        }

        Size[] yuvSizes = map.getOutputSizes(ImageFormat.YUV_420_888);
        Size[] previewSizes = map.getOutputSizes(SurfaceTexture.class);
        if (yuvSizes == null || yuvSizes.length == 0 || previewSizes == null || previewSizes.length == 0) {
            return false;
        }

        selectedCameraId = candidateId;
        Integer orient = candidateChars.get(CameraCharacteristics.SENSOR_ORIENTATION);
        sensorOrientation = orient != null ? orient : 90;
        selectedAfMode = pickBestAfMode(candidateChars.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES));

        analysisSize = chooseAnalysisSize(yuvSizes);
        previewSize = choosePreviewSize(previewSizes, viewWidth, viewHeight, analysisSize);

        synchronized (cameraLock) {
            if (imageReader != null) {
                imageReader.close();
            }
            imageReader = ImageReader.newInstance(
                    analysisSize.getWidth(),
                    analysisSize.getHeight(),
                    ImageFormat.YUV_420_888,
                    2
            );
            imageReader.setOnImageAvailableListener(onImageAvailableListener, cameraHandler);
        }
        return true;
    }

    private static int pickBestAfMode(int[] modes) {
        if (modes == null) {
            return -1;
        }
        for (int m : modes) {
            if (m == CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE) {
                return m;
            }
        }
        for (int m : modes) {
            if (m == CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO) {
                return m;
            }
        }
        for (int m : modes) {
            if (m == CameraMetadata.CONTROL_AF_MODE_AUTO) {
                return m;
            }
        }
        return -1;
    }

    private static Size chooseAnalysisSize(Size[] sizes) {
        final int targetPixels = 1280 * 720;
        Size bestPreferred = null;
        int bestPreferredDiff = Integer.MAX_VALUE;
        Size bestFallback = sizes[0];
        int bestFallbackDiff = Integer.MAX_VALUE;

        for (Size s : sizes) {
            int w = s.getWidth();
            int h = s.getHeight();
            int diff = Math.abs(w * h - targetPixels);
            if (w >= 640 && h >= 480 && w <= 1920 && h <= 1440) {
                if (diff < bestPreferredDiff) {
                    bestPreferred = s;
                    bestPreferredDiff = diff;
                }
            }
            if (diff < bestFallbackDiff) {
                bestFallback = s;
                bestFallbackDiff = diff;
            }
        }
        return bestPreferred != null ? bestPreferred : bestFallback;
    }

    private static Size choosePreviewSize(Size[] sizes, int viewWidth, int viewHeight, Size matchRatio) {
        double targetRatio = (double) matchRatio.getWidth() / (double) matchRatio.getHeight();
        int targetLong = Math.max(1280, Math.min(1920, Math.max(viewWidth, viewHeight)));
        int targetShort = Math.max(720, Math.min(1080, Math.min(viewWidth, viewHeight)));

        Size bestMatch = null;
        int bestMatchScore = Integer.MAX_VALUE;
        Size bestAny = sizes[0];
        int bestAnyScore = Integer.MAX_VALUE;

        for (Size s : sizes) {
            int w = s.getWidth();
            int h = s.getHeight();
            if (w > 1920 || h > 1440) {
                continue;
            }
            int score = Math.abs(w - targetLong) + Math.abs(h - targetShort);
            double ratio = (double) w / (double) h;
            if (Math.abs(ratio - targetRatio) <= 0.03 && w >= 640 && h >= 480) {
                if (score < bestMatchScore) {
                    bestMatch = s;
                    bestMatchScore = score;
                }
            }
            if (score < bestAnyScore) {
                bestAny = s;
                bestAnyScore = score;
            }
        }
        return bestMatch != null ? bestMatch : bestAny;
    }

    private int getDisplayRotation() {
        if (Build.VERSION.SDK_INT >= 30) {
            Display d = getDisplay();
            return d != null ? d.getRotation() : Surface.ROTATION_0;
        }
        @SuppressWarnings("deprecation")
        int rot = getWindowManager().getDefaultDisplay().getRotation();
        return rot;
    }

    /** Applies a uniform center-crop Matrix to TextureView so preview never stretches. */
    private void configureTransform(int viewWidth, int viewHeight) {
        if (textureView == null || previewSize == null || viewWidth <= 0 || viewHeight <= 0) {
            return;
        }
        int rotation = getDisplayRotation();
        boolean swapped = (sensorOrientation == 90 || sensorOrientation == 270);
        int uprightW = swapped ? previewSize.getHeight() : previewSize.getWidth();
        int uprightH = swapped ? previewSize.getWidth() : previewSize.getHeight();

        Matrix matrix = new Matrix();
        float centerX = viewWidth / 2f;
        float centerY = viewHeight / 2f;

        if (rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270) {
            RectF viewRect = new RectF(0, 0, viewWidth, viewHeight);
            RectF bufferRect = new RectF(0, 0, previewSize.getHeight(), previewSize.getWidth());
            bufferRect.offset(centerX - bufferRect.centerX(), centerY - bufferRect.centerY());
            matrix.setRectToRect(viewRect, bufferRect, Matrix.ScaleToFit.FILL);
            float scale = Math.max(
                    (float) viewHeight / previewSize.getHeight(),
                    (float) viewWidth / previewSize.getWidth()
            );
            matrix.postScale(scale, scale, centerX, centerY);
            matrix.postRotate(90f * (rotation - 2), centerX, centerY);
        } else {
            float scale = Math.max(
                    (float) viewWidth / uprightW,
                    (float) viewHeight / uprightH
            );
            float sx = (scale * uprightW) / viewWidth;
            float sy = (scale * uprightH) / viewHeight;
            matrix.setScale(sx, sy, centerX, centerY);
            if (rotation == Surface.ROTATION_180) {
                matrix.postRotate(180f, centerX, centerY);
            }
        }
        runOnUiThread(() -> {
            if (textureView != null) {
                textureView.setTransform(matrix);
            }
        });
    }

    private final CameraDevice.StateCallback stateCallback = new CameraDevice.StateCallback() {
        @Override
        public void onOpened(CameraDevice camera) {
            synchronized (cameraLock) {
                if (closing || resultDelivered) {
                    camera.close();
                    return;
                }
                cameraDevice = camera;
            }
            createCameraPreviewSession();
        }

        @Override
        public void onDisconnected(CameraDevice camera) {
            synchronized (cameraLock) {
                if (cameraDevice == camera) {
                    cameraDevice = null;
                }
            }
            camera.close();
        }

        @Override
        public void onError(CameraDevice camera, int error) {
            synchronized (cameraLock) {
                if (cameraDevice == camera) {
                    cameraDevice = null;
                }
            }
            camera.close();
            Log.w(TAG, "CameraDevice error=" + error);
            if (!closing && !resultDelivered) {
                runOnUiThread(() -> finishWithError("camera_error", "相机启动失败，请改用手动粘贴"));
            }
        }
    };

    @SuppressWarnings("deprecation")
    private void createCameraPreviewSession() {
        SurfaceTexture texture = textureView != null ? textureView.getSurfaceTexture() : null;
        if (texture == null || previewSize == null) {
            return;
        }
        texture.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
        Surface preview;
        ImageReader reader;
        CameraDevice device;
        synchronized (cameraLock) {
            if (closing || cameraDevice == null || imageReader == null) {
                return;
            }
            if (previewSurface != null) {
                previewSurface.release();
            }
            previewSurface = new Surface(texture);
            preview = previewSurface;
            reader = imageReader;
            device = cameraDevice;
        }

        try {
            CaptureRequest.Builder builder = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            builder.addTarget(preview);
            builder.addTarget(reader.getSurface());
            if (selectedAfMode >= 0) {
                builder.set(CaptureRequest.CONTROL_AF_MODE, selectedAfMode);
            }
            builder.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON);
            builder.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_AUTO);

            device.createCaptureSession(
                    Arrays.asList(preview, reader.getSurface()),
                    new CameraCaptureSession.StateCallback() {
                        @Override
                        public void onConfigured(CameraCaptureSession session) {
                            synchronized (cameraLock) {
                                if (closing || cameraDevice == null) {
                                    session.close();
                                    return;
                                }
                                captureSession = session;
                            }
                            try {
                                session.setRepeatingRequest(builder.build(), null, cameraHandler);
                            } catch (CameraAccessException | IllegalStateException e) {
                                Log.w(TAG, "setRepeatingRequest failed: " + e.getMessage());
                            }
                        }

                        @Override
                        public void onConfigureFailed(CameraCaptureSession session) {
                            Log.w(TAG, "CameraCaptureSession configuration failed");
                            if (!closing && !resultDelivered) {
                                runOnUiThread(() -> finishWithError("camera_error", "相机预览初始化失败，请改用手动粘贴"));
                            }
                        }
                    },
                    cameraHandler
            );
        } catch (CameraAccessException | IllegalStateException e) {
            Log.w(TAG, "createCameraPreviewSession threw: " + e.getMessage());
            if (!closing && !resultDelivered) {
                runOnUiThread(() -> finishWithError("camera_error", "无法创建相机预览，请改用手动粘贴"));
            }
        }
    }

    private void closeCamera() {
        closing = true;
        synchronized (cameraLock) {
            if (captureSession != null) {
                try {
                    captureSession.close();
                } catch (Throwable ignored) {
                }
                captureSession = null;
            }
            if (cameraDevice != null) {
                try {
                    cameraDevice.close();
                } catch (Throwable ignored) {
                }
                cameraDevice = null;
            }
            if (imageReader != null) {
                try {
                    imageReader.close();
                } catch (Throwable ignored) {
                }
                imageReader = null;
            }
            if (previewSurface != null) {
                try {
                    previewSurface.release();
                } catch (Throwable ignored) {
                }
                previewSurface = null;
            }
        }
    }

    private final ImageReader.OnImageAvailableListener onImageAvailableListener = reader -> {
        Image image = null;
        try {
            image = reader.acquireLatestImage();
            if (image == null || closing || resultDelivered) {
                return;
            }
            long now = SystemClock.elapsedRealtime();
            if (now - lastAnalyzeAtMs < ANALYZE_INTERVAL_MS) {
                return;
            }
            lastAnalyzeAtMs = now;
            analyzeYuvFrame(image);
        } catch (Throwable t) {
            Log.w(TAG, "Frame analysis error: " + t.getClass().getSimpleName());
        } finally {
            if (image != null) {
                try {
                    image.close();
                } catch (Throwable ignored) {
                }
            }
        }
    };

    private void analyzeYuvFrame(Image image) {
        int width = image.getWidth();
        int height = image.getHeight();
        if (width <= 0 || height <= 0) {
            return;
        }
        Image.Plane[] planes = image.getPlanes();
        if (planes == null || planes.length == 0) {
            return;
        }
        Image.Plane yPlane = planes[0];
        ByteBuffer buffer = yPlane.getBuffer();
        int rowStride = yPlane.getRowStride();
        int pixelStride = yPlane.getPixelStride();
        int required = width * height;
        if (yBuffer == null || yBuffer.length != required) {
            yBuffer = new byte[required];
        }

        buffer.rewind();
        int capacity = buffer.remaining();
        if (pixelStride == 1 && rowStride == width && capacity >= required) {
            buffer.get(yBuffer, 0, required);
        } else {
            for (int row = 0; row < height; row++) {
                int rowStart = row * rowStride;
                if (rowStart >= capacity) {
                    break;
                }
                buffer.position(rowStart);
                int dstOffset = row * width;
                if (pixelStride == 1) {
                    int readable = Math.min(width, capacity - rowStart);
                    buffer.get(yBuffer, dstOffset, readable);
                } else {
                    int maxCols = Math.min(width, (capacity - rowStart + pixelStride - 1) / pixelStride);
                    for (int col = 0; col < maxCols; col++) {
                        yBuffer[dstOffset + col] = buffer.get(rowStart + col * pixelStride);
                    }
                }
            }
        }

        PlanarYUVLuminanceSource fullSource = new PlanarYUVLuminanceSource(
                yBuffer, width, height, 0, 0, width, height, false
        );

        Result result = null;
        int cropSide = Math.min(width, height) * 4 / 5;
        if (cropSide >= 120) {
            LuminanceSource centerSource = fullSource.crop(
                    (width - cropSide) / 2,
                    (height - cropSide) / 2,
                    cropSide,
                    cropSide
            );
            result = decodeLuminance(centerSource);
        }
        if (result == null) {
            result = decodeLuminance(fullSource);
        }
        if (result == null) {
            return;
        }

        String text = result.getText();
        if (text == null || text.trim().isEmpty()) {
            return;
        }
        String trimmed = text.trim();
        PairingPayload payload = PairingPayload.parse(trimmed);
        if (payload != null) {
            resultDelivered = true;
            mainHandler.post(() -> {
                Intent data = new Intent();
                data.putExtra(EXTRA_RAW_RESULT, trimmed);
                setResult(RESULT_OK, data);
                finish();
            });
            return;
        }

        long now = SystemClock.elapsedRealtime();
        if (now - lastInvalidWarnAtMs >= INVALID_QR_COOLDOWN_MS || !trimmed.equals(lastInvalidContent)) {
            lastInvalidWarnAtMs = now;
            lastInvalidContent = trimmed;
            mainHandler.post(this::showInvalidQrHint);
        }
    }

    private Result decodeLuminance(LuminanceSource source) {
        Result res = decodeWithBinarizer(new HybridBinarizer(source));
        if (res != null) {
            return res;
        }
        return decodeWithBinarizer(new GlobalHistogramBinarizer(source));
    }

    private Result decodeWithBinarizer(Binarizer binarizer) {
        try {
            return qrReader.decode(new BinaryBitmap(binarizer), decodeHints);
        } catch (ReaderException ignored) {
            return null;
        } finally {
            qrReader.reset();
        }
    }

    private void showInvalidQrHint() {
        if (warningView == null || closing || resultDelivered) {
            return;
        }
        mainHandler.removeCallbacks(hideWarningRunnable);
        warningView.animate().cancel();
        warningView.setVisibility(View.VISIBLE);
        warningView.animate().alpha(1f).setDuration(150L).start();
        mainHandler.postDelayed(hideWarningRunnable, WARNING_DISPLAY_MS);
    }

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP,
                value,
                getResources().getDisplayMetrics()
        ));
    }

    /** Circular dark frosted close button with a crisp geometric X glyph. */
    private final class CloseButtonView extends View {
        private final Paint iconPaint = new Paint(Paint.ANTI_ALIAS_FLAG);

        CloseButtonView(Context context) {
            super(context);
            GradientDrawable bg = new GradientDrawable();
            bg.setShape(GradientDrawable.OVAL);
            bg.setColor(0x8818181C);
            bg.setStroke(dp(1), 0x26FFFFFF);
            setBackground(bg);

            iconPaint.setColor(0xFFF2F1EE);
            iconPaint.setStyle(Paint.Style.STROKE);
            iconPaint.setStrokeCap(Paint.Cap.ROUND);
            iconPaint.setStrokeWidth(dp(2));
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            float cx = getWidth() / 2f;
            float cy = getHeight() / 2f;
            float r = Math.min(getWidth(), getHeight()) * 0.19f;
            canvas.drawLine(cx - r, cy - r, cx + r, cy + r, iconPaint);
            canvas.drawLine(cx + r, cy - r, cx - r, cy + r, iconPaint);
        }
    }

    /** Dark scrim cutout with rounded corner brackets and a restrained scanning line. */
    private final class ScannerOverlayView extends View {
        private final Paint scrimPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint frameHairlinePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint bracketPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Paint scanLinePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path scrimPath = new Path();
        private final Path bracketPath = new Path();
        private final RectF cutoutRect = new RectF();
        private final RectF arcRect = new RectF();

        private float cornerRadius;
        private float armLength;
        private float scanFraction = 0f;
        private ValueAnimator scanAnimator;

        ScannerOverlayView(Context context) {
            super(context);
            cornerRadius = dp(24);
            armLength = dp(24);

            scrimPaint.setColor(0xA80A0A0D);
            scrimPaint.setStyle(Paint.Style.FILL);

            frameHairlinePaint.setColor(0x24FFFFFF);
            frameHairlinePaint.setStyle(Paint.Style.STROKE);
            frameHairlinePaint.setStrokeWidth(dp(1));

            bracketPaint.setColor(0xEFF2F1EE);
            bracketPaint.setStyle(Paint.Style.STROKE);
            bracketPaint.setStrokeWidth(dp(3));
            bracketPaint.setStrokeCap(Paint.Cap.ROUND);
            bracketPaint.setStrokeJoin(Paint.Join.ROUND);

            scanLinePaint.setStyle(Paint.Style.STROKE);
            scanLinePaint.setStrokeWidth(dp(2));
            scanLinePaint.setStrokeCap(Paint.Cap.ROUND);
        }

        void startScanAnimation() {
            if (!ValueAnimator.areAnimatorsEnabled()) {
                scanFraction = 0.5f;
                invalidate();
                return;
            }
            if (scanAnimator != null && scanAnimator.isRunning()) {
                return;
            }
            scanAnimator = ValueAnimator.ofFloat(0.12f, 0.88f);
            scanAnimator.setDuration(2400L);
            scanAnimator.setRepeatCount(ValueAnimator.INFINITE);
            scanAnimator.setRepeatMode(ValueAnimator.REVERSE);
            scanAnimator.setInterpolator(new AccelerateDecelerateInterpolator());
            scanAnimator.addUpdateListener(anim -> {
                scanFraction = (float) anim.getAnimatedValue();
                invalidate();
            });
            scanAnimator.start();
        }

        void stopScanAnimation() {
            if (scanAnimator != null) {
                scanAnimator.cancel();
                scanAnimator = null;
            }
        }

        @Override
        protected void onSizeChanged(int w, int h, int oldw, int oldh) {
            super.onSizeChanged(w, h, oldw, oldh);
            float rawSide = Math.min(w, h) * 0.66f;
            float side = Math.max(dp(216), Math.min(dp(276), rawSide));
            float left = (w - side) / 2f;
            float top = h * 0.45f - side / 2f;
            cutoutRect.set(left, top, left + side, top + side);

            scrimPath.reset();
            scrimPath.setFillType(Path.FillType.EVEN_ODD);
            scrimPath.addRect(0f, 0f, w, h, Path.Direction.CW);
            scrimPath.addRoundRect(cutoutRect, cornerRadius, cornerRadius, Path.Direction.CW);

            buildBrackets();

            float inset = dp(18);
            scanLinePaint.setShader(new LinearGradient(
                    cutoutRect.left + inset, 0f,
                    cutoutRect.right - inset, 0f,
                    new int[]{Color.TRANSPARENT, 0xCCFF8A6E, 0xCCFF9A3E, Color.TRANSPARENT},
                    new float[]{0f, 0.25f, 0.75f, 1f},
                    Shader.TileMode.CLAMP
            ));
        }

        private void buildBrackets() {
            bracketPath.reset();
            float l = cutoutRect.left;
            float t = cutoutRect.top;
            float r = cutoutRect.right;
            float b = cutoutRect.bottom;
            float rad = cornerRadius;
            float arm = armLength;

            // Top-left
            bracketPath.moveTo(l, t + rad + arm);
            bracketPath.lineTo(l, t + rad);
            arcRect.set(l, t, l + rad * 2f, t + rad * 2f);
            bracketPath.arcTo(arcRect, 180f, 90f, false);
            bracketPath.lineTo(l + rad + arm, t);

            // Top-right
            bracketPath.moveTo(r - rad - arm, t);
            bracketPath.lineTo(r - rad, t);
            arcRect.set(r - rad * 2f, t, r, t + rad * 2f);
            bracketPath.arcTo(arcRect, 270f, 90f, false);
            bracketPath.lineTo(r, t + rad + arm);

            // Bottom-right
            bracketPath.moveTo(r, b - rad - arm);
            bracketPath.lineTo(r, b - rad);
            arcRect.set(r - rad * 2f, b - rad * 2f, r, b);
            bracketPath.arcTo(arcRect, 0f, 90f, false);
            bracketPath.lineTo(r - rad - arm, b);

            // Bottom-left
            bracketPath.moveTo(l + rad + arm, b);
            bracketPath.lineTo(l + rad, b);
            arcRect.set(l, b - rad * 2f, l + rad * 2f, b);
            bracketPath.arcTo(arcRect, 90f, 90f, false);
            bracketPath.lineTo(l, b - rad - arm);
        }

        @Override
        protected void onDraw(Canvas canvas) {
            super.onDraw(canvas);
            if (cutoutRect.isEmpty()) {
                return;
            }
            canvas.drawPath(scrimPath, scrimPaint);
            canvas.drawRoundRect(cutoutRect, cornerRadius, cornerRadius, frameHairlinePaint);
            canvas.drawPath(bracketPath, bracketPaint);

            float y = cutoutRect.top + cutoutRect.height() * scanFraction;
            float inset = dp(18);
            canvas.drawLine(cutoutRect.left + inset, y, cutoutRect.right - inset, y, scanLinePaint);
        }
    }
}
