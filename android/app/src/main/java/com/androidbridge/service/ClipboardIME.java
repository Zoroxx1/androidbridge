package com.androidbridge.service;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.inputmethodservice.InputMethodService;
import com.androidbridge.features.ClipboardHandler;

/**
 * InputMethodService implementing ClipboardManager.OnPrimaryClipChangedListener
 * to forward clipboard changes to BridgeService.clipboardSyncFromIME().
 */
public class ClipboardIME extends InputMethodService
        implements ClipboardManager.OnPrimaryClipChangedListener {

    private ClipboardManager clipboardManager;

    @Override
    public void onCreate() {
        super.onCreate();
        try {
            clipboardManager = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (clipboardManager != null) {
                clipboardManager.addPrimaryClipChangedListener(this);
            }
        } catch (Throwable ignored) {
        }
    }

    @Override
    public void onDestroy() {
        try {
            if (clipboardManager != null) {
                clipboardManager.removePrimaryClipChangedListener(this);
            }
        } catch (Throwable ignored) {
        }
        clipboardManager = null;
        super.onDestroy();
    }

    @Override
    public void onPrimaryClipChanged() {
        try {
            BridgeService service = BridgeService.Companion.getInstance();
            if (service == null || !service.isConnected()) return;
            if (clipboardManager == null) return;

            ClipDescription desc = clipboardManager.getPrimaryClipDescription();
            if (desc == null || ClipboardHandler.Companion.isSensitiveClip(desc)) return;

            ClipData clip = clipboardManager.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) return;

            CharSequence raw = clip.getItemAt(0).coerceToText(this);
            if (raw == null) return;

            String text = raw.toString();
            if (!text.isEmpty() && !service.isClipboardLoopBack(text)) {
                service.clipboardSyncFromIME(text);
            }
        } catch (Throwable ignored) {
        }
    }
}
