package io.github.iamallyouneed.tacit;

import android.content.Context;
import android.os.Build;
import android.os.Looper;
import android.text.Editable;
import android.text.Selection;
import android.text.SpannableStringBuilder;
import android.view.KeyEvent;
import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.ExtractedText;
import android.view.inputmethod.ExtractedTextRequest;
import android.view.inputmethod.SurroundingText;

/** Runs the service against Android's real composing-span and selection behavior. */
public final class CursorSmoke {
    private static final class Service extends TacitIme {
        InputConnection connection;

        @Override
        public InputConnection getCurrentInputConnection() {
            return connection;
        }
    }

    private static void set(Service service, String name, Object value) throws Exception {
        java.lang.reflect.Field field = TacitIme.class.getDeclaredField(name);
        field.setAccessible(true);
        field.set(service, value);
    }

    private static void type(Service service, String keys) {
        for (char key : keys.toCharArray()) {
            int code = key == ' ' ? KeyEvent.KEYCODE_SPACE : KeyEvent.KEYCODE_A + key - 'a';
            service.onKeyDown(code, new KeyEvent(KeyEvent.ACTION_DOWN, code));
        }
    }

    private static String repeat(String unit, int count) {
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < count; i++) out.append(unit);
        return out.toString();
    }

    private static Service open(long handle, InputConnection connection) throws Exception {
        Service service = new Service();
        service.connection = connection;
        set(service, "ime", handle);
        set(service, "active", true);
        return service;
    }

    private static BaseInputConnection editable(Context context, Editable text) {
        return new BaseInputConnection(new View(context), true) {
            @Override public Editable getEditable() { return text; }
        };
    }

    private static void check(Context context, String dir, String prefix, String keys,
            int start, int end, boolean editorFinished) throws Exception {
        long handle = Native.nativeCreate(dir);
        if (handle == 0) throw new AssertionError("nativeCreate returned null");
        try {
            Native.nativeActivate(handle, "cursor-smoke");
            Editable text = new SpannableStringBuilder(prefix);
            Selection.setSelection(text, text.length());
            BaseInputConnection connection = editable(context, text);
            Service service = open(handle, connection);
            type(service, keys);
            int old = text.length();
            String original = text.toString();
            int composingStart = BaseInputConnection.getComposingSpanStart(text);
            int composingEnd = BaseInputConnection.getComposingSpanEnd(text);
            service.onUpdateSelection(old - 1, old - 1, old, old, composingStart, composingEnd);
            if (Native.nativeReadings(handle).isEmpty()) {
                throw new AssertionError("normal typing ended the composition");
            }
            connection.setSelection(start, end);
            if (editorFinished) connection.finishComposingText();
            service.onUpdateSelection(old, old, start, end,
                    BaseInputConnection.getComposingSpanStart(text),
                    BaseInputConnection.getComposingSpanEnd(text));
            boolean retained = !Native.nativeReadings(handle).isEmpty();
            type(service, "hello ");
            String expected = original.substring(0, start) + "hello " + original.substring(end);
            if (!text.toString().equals(expected)) {
                throw new AssertionError("cursor " + start + ": expected " + expected + ", got " + text);
            }
            if (retained) throw new AssertionError("cursor move retained the old word");
        } finally {
            Native.nativeDestroy(handle);
        }
    }

    private static void checkWindowEnd(Context context, String dir) throws Exception {
        long handle = Native.nativeCreate(dir);
        if (handle == 0) throw new AssertionError("nativeCreate returned null");
        try {
            Native.nativeActivate(handle, "cursor-smoke");
            String prefix = repeat("가", 58);
            Editable text = new SpannableStringBuilder(prefix);
            Selection.setSelection(text, text.length());
            Service service = open(handle, editable(context, text));
            type(service, "hello ");
            if (text.length() != 64) throw new AssertionError("window length: " + text.length());
            KeyEvent shiftEscape = new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_ESCAPE, 0, KeyEvent.META_SHIFT_ON);
            service.onKeyDown(KeyEvent.KEYCODE_ESCAPE, shiftEscape);
            String expected = prefix + "ㅗ디ㅣㅐ ";
            if (!text.toString().equals(expected)) {
                throw new AssertionError("shift+esc at 64: expected " + expected + ", got " + text);
            }
        } finally {
            Native.nativeDestroy(handle);
        }
    }

    private static void checkSelectionAndFallback(Context context, String dir) throws Exception {
        long handle = Native.nativeCreate(dir);
        if (handle == 0) throw new AssertionError("nativeCreate returned null");
        try {
            Native.nativeActivate(handle, "cursor-smoke");
            String prefix = repeat("가", 58);
            Editable text = new SpannableStringBuilder(prefix + "tail");
            Selection.setSelection(text, prefix.length());
            BaseInputConnection ic = editable(context, text);
            Service service = open(handle, ic);
            type(service, "hello ");
            if (!text.toString().equals(prefix + "hello tail")) throw new AssertionError("before selection: " + text);
            ic.setSelection(64, 68);
            if (Selection.getSelectionStart(text) != 64 || Selection.getSelectionEnd(text) != 68) {
                throw new AssertionError("initial selection: " + Selection.getSelectionStart(text) + ".." + Selection.getSelectionEnd(text));
            }
            SurroundingText probe = ic.getSurroundingText(64, 0, 0);
            if (probe != null && probe.getSelectionStart() == probe.getSelectionEnd()) {
                throw new AssertionError("selection not exposed: " + probe.getSelectionStart() + ", selected=" + ic.getSelectedText(0));
            }
            KeyEvent cycle = new KeyEvent(0, 0, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_ESCAPE, 0, KeyEvent.META_SHIFT_ON);
            java.lang.reflect.Method send = TacitIme.class.getDeclaredMethod("send", InputConnection.class,
                    int.class, int.class, int.class, boolean.class);
            send.setAccessible(true);
            if ((boolean) send.invoke(service, ic, Native.CYCLE, 0, KeyEvent.KEYCODE_ESCAPE, false)) {
                throw new AssertionError("selected range must not be cycled: " + text + " " + Selection.getSelectionStart(text) + ".." + Selection.getSelectionEnd(text));
            }
            if (!text.toString().equals(prefix + "hello tail") || Selection.getSelectionStart(text) != 64
                    || Selection.getSelectionEnd(text) != 68) throw new AssertionError("selected text replaced: " + text);

            Native.nativeActivate(handle, "cursor-smoke");
            text.clear();
            Selection.setSelection(text, 0);
            ic = Limited.create(context, text, 32);
            service = open(handle, ic);
            type(service, "hellohello");
            ic.finishComposingText();
            ic.setSelection(5, 5);
            send.invoke(service, ic, Native.PRINTABLE, (int) ' ', KeyEvent.KEYCODE_SPACE, true);
            if (!text.toString().equals("hello hello")) throw new AssertionError("restored stale suffix: " + text);

            Native.nativeActivate(handle, "cursor-smoke");
            text.replace(0, text.length(), "hello ");
            Selection.setSelection(text, 6);
            service = open(handle, ic);
            service.onUpdateSelection(0, 0, 6, 6, -1, -1);
            type(service, "hello ");
            ic.setSelection(6, 6);
            if ((boolean) send.invoke(service, ic, Native.CYCLE, 0, KeyEvent.KEYCODE_ESCAPE, false)
                    || !text.toString().equals("hello hello ")) throw new AssertionError("stale position: " + text);

            Native.nativeActivate(handle, "cursor-smoke");
            text.replace(0, text.length(), "hello ");
            Selection.setSelection(text, 6);
            service = open(handle, ic);
            service.onUpdateSelection(0, 0, 6, 6, -1, -1);
            type(service, "hello");
            ic.finishComposingText();
            ic.setSelection(0, 0);
            if ((boolean) send.invoke(service, ic, Native.CYCLE, 0, KeyEvent.KEYCODE_ESCAPE, false)
                    || !Native.nativeReadings(handle).isEmpty()) throw new AssertionError("stale composition retained");
            ic.setSelection(5, 5);
            send.invoke(service, ic, Native.PRINTABLE, (int) ' ', KeyEvent.KEYCODE_SPACE, true);
            if (!text.toString().equals("hello  hello")) throw new AssertionError("duplicate after refusal: " + text);

            Native.nativeActivate(handle, "cursor-smoke");
            text.replace(0, text.length(), "tail");
            Selection.setSelection(text, 0);
            ic = editable(context, text);
            service = open(handle, ic);
            type(service, "hello");
            ic.finishComposingText();
            ic.setSelection(5, 9);
            if ((boolean) send.invoke(service, ic, Native.CYCLE, 0, KeyEvent.KEYCODE_ESCAPE, false)
                    || !text.toString().equals("hellotail") || Selection.getSelectionEnd(text) != 9) {
                throw new AssertionError("active composition overwrote external selection: " + text);
            }

            // A fresh service does not know the composing span retained by the editor.
            Native.nativeActivate(handle, "cursor-smoke");
            ic.setComposingRegion(0, 5);
            ic.setSelection(5, 9);
            service = open(handle, ic);
            if ((boolean) send.invoke(service, ic, Native.CYCLE, 0, KeyEvent.KEYCODE_ESCAPE, false)
                    || BaseInputConnection.getComposingSpanStart(text) >= 0) {
                throw new AssertionError("retained editor mark after restart");
            }
            send.invoke(service, ic, Native.PRINTABLE, (int) ' ', KeyEvent.KEYCODE_SPACE, true);
            if (!text.toString().equals("hello ")) throw new AssertionError("wrong replacement after restart: " + text);

            // This correction learns a new reading. Run it after the original-reading cases.
            Native.nativeActivate(handle, "cursor-smoke");
            text.clear();
            Selection.setSelection(text, 0);
            ic = Limited.create(context, text, 32);
            service = open(handle, ic);
            service.onUpdateSelection(0, 0, 0, 0, -1, -1);
            type(service, "hello ");
            service.onUpdateSelection(0, 0, 6, 6, -1, -1);
            service.onKeyDown(KeyEvent.KEYCODE_ESCAPE, cycle);
            if (!text.toString().equals("ㅗ디ㅣㅐ ")) throw new AssertionError("legacy cycle: " + text);
        } finally {
            Native.nativeDestroy(handle);
        }
    }

    private static void checkLimited(Context context, String dir) throws Exception {
        long handle = Native.nativeCreate(dir);
        if (handle == 0) throw new AssertionError("nativeCreate returned null");
        try {
            Native.nativeActivate(handle, "cursor-smoke");
            String prefix = repeat("메모 ", 11);
            Editable text = new SpannableStringBuilder(prefix);
            Selection.setSelection(text, text.length());
            Service service = open(handle, Limited.create(context, text, 32));
            type(service, "dk");
            if (!text.toString().equals(prefix + "아")) {
                throw new AssertionError("limited d,k: " + text);
            }
            int composingStart = BaseInputConnection.getComposingSpanStart(text);
            int composingEnd = BaseInputConnection.getComposingSpanEnd(text);
            if (composingStart < 0 || composingEnd <= composingStart) {
                throw new AssertionError("limited d,k lost the composition span");
            }
            type(service, " ");
            if (!text.toString().equals(prefix + "아 ")) {
                throw new AssertionError("limited commit: " + text);
            }
        } finally {
            Native.nativeDestroy(handle);
        }
    }

    private static void checkLongComposition(Context context, String dir) throws Exception {
        long handle = Native.nativeCreate(dir);
        if (handle == 0) throw new AssertionError("nativeCreate returned null");
        try {
            Native.nativeActivate(handle, "cursor-smoke");
            String word = repeat("hello", 13);
            if (word.length() != 65) throw new AssertionError("test word length: " + word.length());
            Editable text = new SpannableStringBuilder();
            Selection.setSelection(text, 0);
            Service service = open(handle, editable(context, text));
            type(service, word);
            if (!text.toString().equals(word)) {
                throw new AssertionError("long composition: " + text);
            }
            int composingStart = BaseInputConnection.getComposingSpanStart(text);
            int composingEnd = BaseInputConnection.getComposingSpanEnd(text);
            if (composingEnd - composingStart != 65) {
                throw new AssertionError("long composition span: " + composingStart + ".." + composingEnd);
            }
            type(service, " ");
            if (!text.toString().equals(word + " ")) {
                throw new AssertionError("long commit: " + text);
            }
        } finally {
            Native.nativeDestroy(handle);
        }
    }

    /** API 31+ connection whose editor caps its reads and reports no absolute offset. */
    private static final class Limited {
        static BaseInputConnection create(Context context, Editable text, int limit) {
            return new BaseInputConnection(new View(context), true) {
                @Override public Editable getEditable() { return text; }
                @Override public CharSequence getTextBeforeCursor(int length, int flags) {
                    return super.getTextBeforeCursor(Math.min(length, limit), flags);
                }
                @Override public ExtractedText getExtractedText(ExtractedTextRequest request, int flags) {
                    ExtractedText result = new ExtractedText();
                    result.selectionStart = Selection.getSelectionStart(text);
                    result.selectionEnd = Selection.getSelectionEnd(text);
                    return result;
                }
                @Override public SurroundingText getSurroundingText(
                        int beforeLength, int afterLength, int flags) {
                    return null;
                }
            };
        }
    }

    public static void main(String[] args) throws Exception {
        Thread.setDefaultUncaughtExceptionHandler((thread, error) -> {
            error.printStackTrace();
            System.exit(1);
        });
        Looper.prepareMainLooper();
        Class<?> thread = Class.forName("android.app.ActivityThread");
        Object activityThread = thread.getMethod("systemMain").invoke(null);
        Context context = (Context) thread.getMethod("getSystemContext").invoke(activityThread);
        check(context, args[0], "메모: ", "dkssud", 0, 0, false);
        check(context, args[0], "메모: ", "dkssud", 5, 5, false);
        check(context, args[0], "메모: ", "dkssud", 0, 2, false);
        check(context, args[0], "hello ", "hello", 5, 5, false);
        check(context, args[0], "hello ", "hello", 5, 5, true);
        check(context, args[0], repeat("메모 ", 24), "dkssud", 0, 0, false);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            // The successful Shift+Esc scenarios learn different readings of the same word.
            checkWindowEnd(context, java.nio.file.Files.createTempDirectory(
                    java.nio.file.Paths.get(args[0]), "window-").toString());
            checkSelectionAndFallback(context, java.nio.file.Files.createTempDirectory(
                    java.nio.file.Paths.get(args[0]), "selection-").toString());
            checkLimited(context, args[0]);
            checkLongComposition(context, args[0]);
        }
        System.out.println("PASS: Android service cursor/window/limited/long composition");
    }
}
