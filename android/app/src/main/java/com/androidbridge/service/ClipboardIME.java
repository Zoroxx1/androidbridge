package com.androidbridge.service;

import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.inputmethodservice.InputMethodService;
import android.os.Handler;
import android.os.Looper;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.ExtractedText;
import android.view.inputmethod.InputConnection;

/**
 * ClipboardIME — Input Method Service that silently reads clipboard changes in the background.
 *
 * Android 10–17's ClipboardService blocks primaryClip reads from non-focused apps, but
 * InputMethodServices are explicitly exempt from this restriction. When the user sets
 * AndroidBridge as the default keyboard, this IME receives every clipboard change
 * automatically and forwards it to the Mac over the existing TLS WebSocket — no tapping,
 * no opening the app, works for Gemini and all other apps.
 *
 * SEC-04: Sensitive (password-manager) clips are skipped via EXTRA_IS_SENSITIVE check.
 */
public class ClipboardIME extends InputMethodService
    implements ClipboardManager.OnPrimaryClipChangedListener {

    private static final String TAG = "AndroidBridge/ClipboardIME";

    private ClipboardManager clipboard;
    private Handler mainHandler;
    private String lastSentText = "";
    private long lastClipTimestamp = 0L;
    private boolean active = false;

    @Override
    public void onCreate() {
        super.onCreate();
        clipboard = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        mainHandler = new Handler(Looper.getMainLooper());
    }

    @Override
    public void onStartInput(EditorInfo attribute, boolean restarting) {
        super.onStartInput(attribute, restarting);
        active = true;
        startClipboardWatching();
    }

    @Override
    public void onFinishInput() {
        super.onFinishInput();
        active = false;
        stopClipboardWatching();
    }

    @Override
    public InputConnection onStartInputView(EditorInfo attribute, boolean restarting) {
        return null; // We don't need a visual keyboard UI
    }

    @Override
    public void onPrimaryClipChanged() {
        if (!active) return;
        readAndForwardClipboard();
    }

    private void startClipboardWatching() {
        if (clipboard != null) {
            clipboard.addPrimaryClipChangedListener(this);
            readAndForwardClipboard(); // catch up on any pending change
        }
    }

    private void stopClipboardWatching() {
        if (clipboard != null) {
            try {
                clipboard.removePrimaryClipChangedListener(this);
            } catch (Exception ignored) {
                Log.w(TAG, "Failed to remove clipboard change listener", ignored);
            }
        }
    }

    private void readAndForwardClipboard() {
        if (clipboard == null) return;

        android.content.ClipDescription desc = clipboard.getPrimaryClipDescription();
        if (desc == null) return;

        // SEC-04: Skip sensitive password-manager clips
        if (isSensitiveClip(desc)) return;

        long ts = 0L;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
            ts = desc.getTimestamp();
        }
        if (ts > 0L && ts == lastClipTimestamp) return;

        android.content.ClipData clip = clipboard.getPrimaryClip();
        if (clip == null || clip.getItemCount() == 0) return;
        if (ts > 0L) lastClipTimestamp = ts;

        android.content.ClipData.Item item = clip.getItemAt(0);
        CharSequence text = item.getText();
        if (text == null) {
            text = item.coerceToText(this);
        }
        if (text == null) return;
        String textStr = text.toString();
        if (textStr.isEmpty() || textStr.equals(lastSentText)) return;

        lastSentText = textStr;

        // Forward to Mac via BridgeService's clipboard handler
        BridgeService service = BridgeService.instance;
        if (service != null && service.isConnected()) {
            service.clipboardSyncFromIME(textStr);
            android.util.Log.i(TAG, "IME forwarded clipboard (" + textStr.length() + " chars)");
        }
    }

    private boolean isSensitiveClip(android.content.ClipDescription desc) {
        if (desc == null) return false;
        android.os.Bundle extras = desc.getExtras();
        if (extras == null) return false;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.TIRAMISU) {
            if (extras.getBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, false)) return true;
        }
        return extras.getBoolean("android.content.extra.IS_SENSITIVE", false);
    }

    @Override
    public void onDestroy() {
        stopClipboardWatching();
        super.onDestroy();
    }
}
