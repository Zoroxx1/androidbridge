package com.androidbridge.service;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.inputmethodservice.InputMethodService;
import android.os.Build;
import android.util.Log;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import com.androidbridge.features.ClipboardHandler;

/**
 * InputMethodService implementing ClipboardManager.OnPrimaryClipChangedListener
 * to forward clipboard changes to BridgeService.clipboardSyncFromIME().
 */
public class ClipboardIME extends InputMethodService
        implements ClipboardManager.OnPrimaryClipChangedListener {

    private static final String TAG = "AndroidBridge/ClipboardIME";

    private ClipboardManager clipboardManager;
    private String lastSentText = "";
    private long lastClipTimestamp = 0L;
    private boolean listenerRegistered = false;

    @Override
    public void onCreate() {
        super.onCreate();
        clipboardManager = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        startClipboardWatching();
    }

    @Override
    public void onStartInput(EditorInfo attribute, boolean restarting) {
        super.onStartInput(attribute, restarting);
        startClipboardWatching();
    }

    @Override
    public InputConnection onStartInputView(EditorInfo attribute, boolean restarting) {
        return null;
    }

    @Override
    public void onFinishInput() {
        super.onFinishInput();
    }

    @Override
    public void onDestroy() {
        stopClipboardWatching();
        clipboardManager = null;
        super.onDestroy();
    }

    private void startClipboardWatching() {
        if (clipboardManager != null && !listenerRegistered) {
            try {
                clipboardManager.addPrimaryClipChangedListener(this);
                listenerRegistered = true;
            } catch (Throwable t) {
                Log.w(TAG, "addPrimaryClipChangedListener failed: " + t.getMessage());
            }
        }
    }

    private void stopClipboardWatching() {
        if (clipboardManager != null && listenerRegistered) {
            try {
                clipboardManager.removePrimaryClipChangedListener(this);
            } catch (Throwable t) {
                Log.w(TAG, "removePrimaryClipChangedListener failed: " + t.getMessage());
            } finally {
                listenerRegistered = false;
            }
        }
    }

    @Override
    public void onPrimaryClipChanged() {
        try {
            BridgeService service = BridgeService.Companion.getInstance();
            if (service == null || !service.isConnected()) return;
            if (clipboardManager == null) return;

            ClipDescription desc = clipboardManager.getPrimaryClipDescription();
            if (desc == null || ClipboardHandler.Companion.isSensitiveClip(desc)) return;

            long ts = 0L;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ts = desc.getTimestamp();
            }
            if (ts > 0L && ts == lastClipTimestamp) return;

            ClipData clip = clipboardManager.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) return;
            if (ts > 0L) lastClipTimestamp = ts;

            CharSequence raw = clip.getItemAt(0).coerceToText(this);
            if (raw == null) return;

            String text = raw.toString();
            if (!text.isEmpty() && !text.equals(lastSentText) && !service.isClipboardLoopBack(text)) {
                lastSentText = text;
                service.clipboardSyncFromIME(text);
                Log.i(TAG, "IME forwarded clipboard (" + text.length() + " chars)");
            }
        } catch (Throwable t) {
            Log.w(TAG, "onPrimaryClipChanged failed: " + t.getMessage());
        }
    }
}
