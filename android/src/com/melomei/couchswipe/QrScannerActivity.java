package com.melomei.couchswipe;

import android.Manifest;
import android.animation.ValueAnimator;
import android.app.Activity;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.hardware.camera2.*;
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

/** Camera2 + ZXing QR scanner with zero-allocation centered-ROI luminance extraction. */
public final class QrScannerActivity extends Activity implements TextureView.SurfaceTextureListener {
    static final String EXTRA_PAIR_CANDIDATE = "pair_candidate", EXTRA_ERROR_REASON = "error_reason", EXTRA_ERROR_MESSAGE = "error_message";
    private static final String TAG = "CouchSwipeQr";
    private static final Map<DecodeHintType, Object> HINTS = Collections.singletonMap(DecodeHintType.TRY_HARDER, Boolean.TRUE);

    private TextureView textureView;
    private OverlayView overlayView;
    private Object backCallback;
    private Handler camHandler;
    private boolean[] camOpening;
    private CameraDevice camera;
    private ImageReader imageReader;
    private Surface previewSurface;
    private Size previewSize;
    private byte[] roiBuffer;
    private volatile int runGen, sensorOrientation = 90;
    private volatile boolean finished;
    private volatile long warnUntilMs;
    private long lastAnalyzeAt, lastWarnAt;
    private String lastInvalid = "";

    @Override @SuppressWarnings("deprecation")
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        Window w = getWindow();
        w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) w.setDecorFitsSystemWindows(false);
        else w.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
        var root = new FrameLayout(this);
        root.setBackgroundColor(getColor(R.color.bg_dark));
        root.addView(textureView = new TextureView(this));
        root.addView(overlayView = new OverlayView(this));
        setContentView(root);
        backCallback = MainActivity.bindBack(this, this::onBackPressed);
    }

    @Override @SuppressWarnings("deprecation")
    public void onBackPressed() { finishWith(runGen, null, null, null); }
    private int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    private void finishWith(int gen, String pairJson, String errReason, String errMsg) {
        runOnUiThread(() -> {
            if (finished || gen != runGen || isFinishing() || isDestroyed()) return;
            finished = true;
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
        int gen = ++runGen;
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            finishWith(gen, null, "permission_denied", "需要相机权限才能扫码配对");
            return;
        }
        var thread = new HandlerThread("CouchSwipeQr");
        thread.start();
        camHandler = new Handler(thread.getLooper());
        camOpening = new boolean[]{false};
        overlayView.invalidate();
        textureView.setSurfaceTextureListener(this);
        if (textureView.isAvailable()) {
            onSurfaceTextureAvailable(textureView.getSurfaceTexture(), textureView.getWidth(), textureView.getHeight());
        }
    }

    @Override protected void onPause() {
        ++runGen;
        textureView.setSurfaceTextureListener(null);
        Handler h = camHandler;
        boolean[] op = camOpening;
        camHandler = null;
        camOpening = null;
        if (h != null) {
            var t = (HandlerThread) h.getLooper().getThread();
            h.post(() -> {
                if (camera != null) { try { camera.close(); } catch (RuntimeException ignored) {} camera = null; }
                if (imageReader != null) { try { imageReader.close(); } catch (RuntimeException ignored) {} imageReader = null; }
                if (previewSurface != null) { previewSurface.release(); previewSurface = null; }
                if (op == null || !op[0]) t.quitSafely();
            });
            try { t.join(500L); } catch (InterruptedException e) { Thread.currentThread().interrupt(); }
        }
        super.onPause();
    }

    @Override protected void onDestroy() { MainActivity.unbindBack(this, backCallback); backCallback = null; super.onDestroy(); }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture st, int w, int h) {
        int gen = runGen;
        boolean[] op = camOpening;
        Handler handler = camHandler;
        if (handler != null) handler.post(() -> openCamera(gen, op, handler, st, w, h));
    }
    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture st, int w, int h) {
        int gen = runGen;
        if (camHandler != null) camHandler.post(() -> applyTransform(gen, w, h));
    }
    @Override public void onSurfaceTextureUpdated(SurfaceTexture st) {}
    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture st) {
        if (!finished && camHandler != null) finishWith(runGen, null, "camera_error", "相机预览已中断，请重试或手动粘贴");
        return true;
    }

    private void openCamera(int gen, boolean[] op, Handler handler, SurfaceTexture tex, int viewW, int viewH) {
        if (gen != runGen || finished || imageReader != null || op == null) return;
        var thread = (HandlerThread) handler.getLooper().getThread();
        CameraManager cm = getSystemService(CameraManager.class);
        if (cm == null) { finishWith(gen, null, "camera_unavailable", "设备不支持相机服务，请改用手动粘贴"); return; }
        try {
            String camId = null;
            CameraCharacteristics picked = null;
            for (String id : cm.getCameraIdList()) {
                var c = cm.getCameraCharacteristics(id);
                if (c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) == null) continue;
                Integer facing = c.get(CameraCharacteristics.LENS_FACING);
                if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) { camId = id; picked = c; break; }
                if (camId == null) { camId = id; picked = c; }
            }
            var map = picked == null ? null : picked.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            Size[] yuv = map == null ? null : map.getOutputSizes(ImageFormat.YUV_420_888);
            Size[] prev = map == null ? null : map.getOutputSizes(SurfaceTexture.class);
            if (yuv == null || yuv.length == 0 || prev == null || prev.length == 0) {
                finishWith(gen, null, "camera_unavailable", "未找到可用的后置摄像头，请改用手动粘贴");
                return;
            }
            Integer orient = picked.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorOrientation = orient != null ? orient : 90;
            var afs = new HashSet<Integer>();
            int[] modes = picked.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES);
            if (modes != null) for (int m : modes) afs.add(m);
            int afMode = afs.contains(CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE) ? CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                    : afs.contains(CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO) ? CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO
                    : afs.contains(CameraMetadata.CONTROL_AF_MODE_AUTO) ? CameraMetadata.CONTROL_AF_MODE_AUTO : -1;
            Size analysis = chooseSize(yuv);
            previewSize = chooseSize(prev);
            var qrReader = new QRCodeReader();
            imageReader = ImageReader.newInstance(analysis.getWidth(), analysis.getHeight(), ImageFormat.YUV_420_888, 2);
            imageReader.setOnImageAvailableListener(r -> onFrame(gen, r, qrReader), handler);
            applyTransform(gen, viewW, viewH);
            tex.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
            previewSurface = new Surface(tex);
            if (gen != runGen || finished) return;
            op[0] = true;
            cm.openCamera(camId, new CameraDevice.StateCallback() {
                private void release(CameraDevice dev) {
                    op[0] = false;
                    dev.close();
                    if (camera == dev) camera = null;
                    if (camHandler != handler) thread.quitSafely();
                }
                @Override public void onOpened(CameraDevice dev) {
                    op[0] = false;
                    if (gen != runGen || finished) { release(dev); return; }
                    camera = dev;
                    startPreview(gen, handler, dev, afMode);
                }
                @Override public void onDisconnected(CameraDevice dev) {
                    release(dev);
                    finishWith(gen, null, "camera_error", "相机连接已断开，请重试或手动粘贴");
                }
                @Override public void onError(CameraDevice dev, int err) {
                    release(dev);
                    finishWith(gen, null, "camera_error", "相机启动失败，请重试或手动粘贴");
                }
            }, handler);
        } catch (SecurityException se) {
            finishWith(gen, null, "permission_denied", "相机权限不足，请在系统设置中开启");
        } catch (CameraAccessException | RuntimeException e) {
            Log.w(TAG, "Camera open failed: " + e.getMessage());
            finishWith(gen, null, "camera_error", "无法打开相机，请改用手动粘贴");
        }
    }

    @SuppressWarnings("deprecation")
    private void startPreview(int gen, Handler handler, CameraDevice dev, int afMode) {
        try {
            var req = dev.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            req.addTarget(previewSurface);
            req.addTarget(imageReader.getSurface());
            if (afMode >= 0) req.set(CaptureRequest.CONTROL_AF_MODE, afMode);
            req.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON);
            req.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_AUTO);
            dev.createCaptureSession(Arrays.asList(previewSurface, imageReader.getSurface()),
                    new CameraCaptureSession.StateCallback() {
                        @Override public void onConfigured(CameraCaptureSession s) {
                            if (gen != runGen || finished || camera != dev) { s.close(); return; }
                            try { s.setRepeatingRequest(req.build(), null, handler); }
                            catch (CameraAccessException | RuntimeException e) {
                                finishWith(gen, null, "camera_error", "无法启动相机预览，请重试或手动粘贴");
                            }
                        }
                        @Override public void onConfigureFailed(CameraCaptureSession s) {
                            s.close();
                            finishWith(gen, null, "camera_error", "相机预览初始化失败，请重试或手动粘贴");
                        }
                    }, handler);
        } catch (CameraAccessException | RuntimeException e) {
            finishWith(gen, null, "camera_error", "无法创建相机预览，请重试或手动粘贴");
        }
    }

    private void applyTransform(int gen, int viewW, int viewH) {
        if (gen != runGen || previewSize == null || viewW <= 0 || viewH <= 0) return;
        boolean swap = sensorOrientation % 180 != 0;
        float upW = swap ? previewSize.getHeight() : previewSize.getWidth();
        float upH = swap ? previewSize.getWidth() : previewSize.getHeight(), s = Math.max(viewW / upW, viewH / upH);
        var m = new Matrix();
        m.setScale(s * upW / viewW, s * upH / viewH, viewW / 2f, viewH / 2f);
        runOnUiThread(() -> { if (gen == runGen && !finished) textureView.setTransform(m); });
    }

    /** Single stride-aware copy of centered square ROI into reused buffer; zero allocation inside ZXing. */
    private void onFrame(int gen, ImageReader r, QRCodeReader qrReader) {
        if (gen != runGen || finished || r != imageReader) return;
        try (Image img = r.acquireLatestImage()) {
            long now = SystemClock.elapsedRealtime();
            if (img == null || gen != runGen || finished || now - lastAnalyzeAt < 80L) return;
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
                int src = (top + row) * rowStride + left * pixelStride;
                if (src + (side - 1) * pixelStride >= limit) break;
                int dst = row * side;
                if (pixelStride == 1) { buf.position(src); buf.get(roiBuffer, dst, side); }
                else for (int col = 0; col < side; col++) roiBuffer[dst + col] = buf.get(src + col * pixelStride);
            }
            var src = new PlanarYUVLuminanceSource(roiBuffer, side, side, 0, 0, side, side, false);
            Result res = null;
            for (Binarizer bin : new Binarizer[]{new HybridBinarizer(src), new GlobalHistogramBinarizer(src)}) {
                try { res = qrReader.decode(new BinaryBitmap(bin), HINTS); break; }
                catch (ReaderException ignored) {}
                finally { qrReader.reset(); }
            }
            String text = res == null || res.getText() == null ? "" : res.getText().trim();
            if (text.isEmpty()) return;
            PairingPayload payload = PairingPayload.parse(text);
            if (payload != null) finishWith(gen, payload.toJson(), null, null);
            else if (now - lastWarnAt >= 1500L || !text.equals(lastInvalid)) {
                lastWarnAt = now;
                lastInvalid = text;
                warnUntilMs = now + 1800L;
                overlayView.postInvalidate();
            }
        } catch (Throwable t) { Log.w(TAG, "Frame error: " + t.getClass().getSimpleName()); }
    }

    private static Size chooseSize(Size[] sizes) {
        Size best = sizes[0];
        int bestScore = Integer.MAX_VALUE;
        for (Size s : sizes) {
            int w = s.getWidth(), h = s.getHeight(), score = Math.abs(w * h - 921600) + (w < 640 || h < 480 ? 1_000_000 : 0);
            if (w <= 1920 && h <= 1440 && score < bestScore) { best = s; bestScore = score; }
        }
        return best;
    }

    private final class OverlayView extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path cutout = new Path();
        private final RectF box = new RectF(), rect = new RectF(), closeRect = new RectF();
        private final float r24 = dp(24), inset = dp(18), closeSize = dp(42);

        OverlayView(Context ctx) {
            super(ctx);
            setContentDescription("关闭");
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setTextAlign(Paint.Align.CENTER);
        }

        @Override public boolean onTouchEvent(MotionEvent e) {
            float pad = dp(8);
            boolean hit = e.getX() >= closeRect.left - pad && e.getX() <= closeRect.right + pad
                    && e.getY() >= closeRect.top - pad && e.getY() <= closeRect.bottom + pad;
            if (hit && e.getActionMasked() == MotionEvent.ACTION_UP) finishWith(runGen, null, null, null);
            return hit || super.onTouchEvent(e);
        }

        private void drawBox(Canvas c, RectF r, float rad, int fillCol, int strokeCol, int strokeW) {
            if (fillCol != 0) { paint.setStyle(Paint.Style.FILL); paint.setColor(fillCol); c.drawRoundRect(r, rad, rad, paint); }
            paint.setStyle(Paint.Style.STROKE);
            paint.setColor(strokeCol);
            paint.setStrokeWidth(strokeW);
            c.drawRoundRect(r, rad, rad, paint);
        }

        @Override @SuppressWarnings("deprecation")
        protected void onDraw(Canvas c) {
            int w = getWidth(), h = getHeight();
            if (w <= 0 || h <= 0) return;
            float side = Math.max(dp(216), Math.min(dp(276), Math.min(w, h) * 0.66f));
            box.set((w - side) / 2f, h * 0.45f - side / 2f, (w + side) / 2f, h * 0.45f + side / 2f);
            cutout.rewind();
            cutout.addRoundRect(box, r24, r24, Path.Direction.CW);
            WindowInsets wi = getRootWindowInsets();
            int inL = wi == null ? 0 : wi.getSystemWindowInsetLeft(), inT = wi == null ? 0 : wi.getSystemWindowInsetTop();
            int inB = wi == null ? 0 : wi.getSystemWindowInsetBottom();
            c.save(); c.clipOutPath(cutout); c.drawColor(0xA80A0A0D); c.restore();
            drawBox(c, box, r24, 0, 0x24FFFFFF, dp(1));
            c.save();
            float gap = r24 * 2f, pad = dp(4);
            c.clipOutRect(box.left + gap, box.top - pad, box.right - gap, box.bottom + pad);
            c.clipOutRect(box.left - pad, box.top + gap, box.right + pad, box.bottom - gap);
            drawBox(c, box, r24, 0, 0xEFF2F1EE, dp(3));
            c.restore();
            float cl = inL + dp(16), ct = inT + dp(14), cr = closeSize * 0.19f;
            closeRect.set(cl, ct, cl + closeSize, ct + closeSize);
            drawBox(c, closeRect, closeSize / 2f, 0x8818181C, 0x26FFFFFF, dp(1));
            float ccx = closeRect.centerX(), ccy = closeRect.centerY();
            paint.setColor(0xFFF2F1EE);
            paint.setStrokeWidth(dp(2));
            c.drawLine(ccx - cr, ccy - cr, ccx + cr, ccy + cr, paint);
            c.drawLine(ccx + cr, ccy - cr, ccx - cr, ccy + cr, paint);
            boolean anim = ValueAnimator.areAnimatorsEnabled() && camHandler != null;
            float frac = anim ? 0.12f + 0.76f * (float) ((1.0 - Math.cos(Math.PI * (SystemClock.uptimeMillis() % 4800L) / 2400.0)) * 0.5) : 0.5f;
            paint.setColor(0xCCFF9254);
            c.drawLine(box.left + inset, box.top + box.height() * frac, box.right - inset, box.top + box.height() * frac, paint);
            float sp = getResources().getDisplayMetrics().scaledDensity, cx = w / 2f, baseY = h - inB - dp(44);
            paint.setStyle(Paint.Style.FILL);
            paint.setColor(0xE8F2F1EE);
            paint.setTextSize(14f * sp);
            c.drawText("对准 Mac「躺刷」窗口里的配对二维码", cx, baseY, paint);
            long remain = warnUntilMs - SystemClock.elapsedRealtime();
            if (remain > 0) {
                String warn = "这不是「躺刷」配对二维码";
                paint.setTextSize(13f * sp);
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
