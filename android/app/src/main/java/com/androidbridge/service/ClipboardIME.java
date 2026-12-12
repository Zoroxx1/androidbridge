package com.androidbridge.service;

import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.inputmethodservice.InputMethodService;
import android.os.Build;
import android.util.Log;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import com.androidbridge.features.ClipboardHandler;
import com.androidbridge.ui.ClipboardSyncActivity;

/**
 * InputMethodService implementing ClipboardManager.OnPrimaryClipChangedListener
 * to forward clipboard changes to BridgeService.clipboardSyncFromIME().
 */
public class ClipboardIME extends InputMethodService
        implements ClipboardManager.OnPrimaryClipChangedListener {

    private static final String TAG = "AndroidBridge/ClipboardIME";

    private ClipboardManager clipboardManager;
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

            // Direct primaryClip read is DENIED on Android 10+ for background apps,
            // including InputMethodService. Launch ClipboardSyncActivity which gets
            // focus and can read the clipboard — fully automatic, no user tap.
            lastClipTimestamp = ts;

            Intent intent = new Intent(this, ClipboardSyncActivity.class);
            intent.addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK |
                    Intent.FLAG_ACTIVITY_CLEAR_TOP |
                    Intent.FLAG_ACTIVITY_NO_ANIMATION |
                    Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS
            );
            startActivity(intent);

            Log.i(TAG, "IME detected clipboard change, launched sync activity for focus read");
        } catch (Throwable t) {
            Log.w(TAG, "onPrimaryClipChanged failed: " + t.getMessage());
        }
    }
}
