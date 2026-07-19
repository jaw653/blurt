#!/usr/bin/env bash
# ============================================================================
#  Blurt — local text-to-speech for your Mac, powered by Kokoro
# ----------------------------------------------------------------------------
#  One command installs everything:
#
#      bash blurt.sh
#
#  ...or, if this script is hosted somewhere (e.g. a GitHub gist):
#
#      curl -fsSL https://your-url-here/blurt.sh | bash
#
#  What it does:
#    1. Installs uv (a tiny Python manager) if you don't have it
#    2. Creates a private Python 3.12 environment (touches nothing else)
#    3. Installs the Kokoro TTS engine (kokoro-onnx — no PyTorch, ~fast CPU)
#    4. Downloads the Kokoro model (~340 MB, one time, resumable)
#    5. Installs the Blurt GUI and registers ~/Applications/Blurt.app
#       so you can launch it from Spotlight / Launchpad like any app
#
#  Everything lives in:
#    ~/Library/Application Support/Blurt   (engine, model, app code)
#    ~/Applications/Blurt.app              (the launcher)
#
#  To uninstall:  rm -rf "$HOME/Library/Application Support/Blurt" \
#                        "$HOME/Applications/Blurt.app"
#
#  Requires: macOS (Apple Silicon or Intel). No sudo. No Homebrew needed.
# ============================================================================
set -euo pipefail

# ----- pretty output --------------------------------------------------------
BOLD=$'\033[1m'; DIM=$'\033[2m'; GRN=$'\033[32m'; BLU=$'\033[34m'
YLW=$'\033[33m'; RED=$'\033[31m'; RST=$'\033[0m'
step()  { printf '\n%s==>%s %s%s%s\n' "$BLU" "$RST" "$BOLD" "$1" "$RST"; }
ok()    { printf '  %s✓%s %s\n' "$GRN" "$RST" "$1"; }
note()  { printf '  %s·%s %s\n' "$DIM" "$RST" "$1"; }
die()   { printf '\n%s✗ %s%s\n' "$RED" "$1" "$RST" >&2; exit 1; }
trap 'printf "\n%s✗ Something went wrong.%s Re-running the script is safe — it resumes where it left off.\n" "$RED" "$RST" >&2' ERR

[[ "$(uname -s)" == "Darwin" ]] || die "Blurt is a macOS installer — this doesn't look like a Mac."

APP_HOME="$HOME/Library/Application Support/Blurt"
VENV="$APP_HOME/venv"
MODELS="$APP_HOME/models"
APP_BUNDLE="$HOME/Applications/Blurt.app"
MODEL_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx"
VOICES_URL="https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin"

printf '%s\n' "${BOLD}
  ┌─────────────────────────────────────┐
  │   Blurt · local TTS, zero cloud     │
  └─────────────────────────────────────┘${RST}"

mkdir -p "$APP_HOME" "$MODELS" "$HOME/Applications"

# ----- 1. uv ----------------------------------------------------------------
step "Checking for uv (Python manager)"
UV="$(command -v uv || true)"
[[ -z "$UV" && -x "$HOME/.local/bin/uv" ]] && UV="$HOME/.local/bin/uv"
if [[ -z "$UV" ]]; then
  note "Installing uv (small, user-local, from astral.sh)..."
  curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1
  UV="$HOME/.local/bin/uv"
  [[ -x "$UV" ]] || die "uv install failed — check your internet connection and retry."
fi
ok "uv ready ($("$UV" --version | head -1))"

# ----- 2. Python environment ------------------------------------------------
step "Setting up Blurt's private Python 3.12 environment"
if [[ ! -x "$VENV/bin/python" ]]; then
  "$UV" venv --python 3.12 "$VENV" >/dev/null
fi
"$VENV/bin/python" -c "import tkinter" 2>/dev/null || {
  note "Managed Python lacks Tk — rebuilding venv from system python3..."
  rm -rf "$VENV"
  command -v python3 >/dev/null || die "No usable Python with Tk support found."
  "$UV" venv --python "$(command -v python3)" "$VENV" >/dev/null
  "$VENV/bin/python" -c "import tkinter" 2>/dev/null || die "Your Python has no Tk support. Install python.org Python 3.12 and re-run."
}
ok "Python ready ($("$VENV/bin/python" -V))"

note "Installing packages (kokoro-onnx, customtkinter, sounddevice, soundfile, pillow)..."
"$UV" pip install --python "$VENV/bin/python" --quiet kokoro-onnx soundfile sounddevice customtkinter pillow
ok "Packages installed"

# ----- 3. Model download ----------------------------------------------------
step "Fetching the Kokoro voice model (one time, ~340 MB)"
fetch() { # url dest min_bytes label
  local url="$1" dest="$2" min="$3" label="$4"
  local size=0
  [[ -f "$dest" ]] && size=$(stat -f%z "$dest")
  if (( size >= min )); then ok "$label already downloaded"; return; fi
  note "Downloading $label (resumable — safe to re-run if interrupted)..."
  curl -fL --progress-bar -C - -o "$dest" "$url"
  size=$(stat -f%z "$dest")
  (( size >= min )) || die "$label download looks incomplete — re-run the script."
  ok "$label downloaded"
}
fetch "$MODEL_URL"  "$MODELS/kokoro-v1.0.onnx" 300000000 "model (kokoro-v1.0.onnx)"
fetch "$VOICES_URL" "$MODELS/voices-v1.0.bin"   20000000 "voices (voices-v1.0.bin)"

# ----- 4. The Blurt app (GUI) ----------------------------------------------
step "Installing the Blurt app"
cat > "$APP_HOME/blurt_app.py" <<'PYEOF'
"""Blurt — paste text, hear it. Local Kokoro TTS with a sleek little GUI."""
import os
import queue
import re
import threading
import tkinter as tk
from tkinter import filedialog

import customtkinter as ctk
import numpy as np
import sounddevice as sd

APP_HOME = os.path.dirname(os.path.abspath(__file__))
MODEL_PATH = os.path.join(APP_HOME, "models", "kokoro-v1.0.onnx")
VOICES_PATH = os.path.join(APP_HOME, "models", "voices-v1.0.bin")

# name shown in the menu  ->  kokoro voice id
VOICES = {
    "Heart · US female": "af_heart",
    "Bella · US female": "af_bella",
    "Nicole · US female (soft)": "af_nicole",
    "Sarah · US female": "af_sarah",
    "Michael · US male": "am_michael",
    "Adam · US male": "am_adam",
    "Puck · US male": "am_puck",
    "Emma · UK female": "bf_emma",
    "Isabella · UK female": "bf_isabella",
    "George · UK male": "bm_george",
    "Fable · UK male": "bm_fable",
}

BG      = "#0b0d12"
CARD    = "#141824"
CARD_HI = "#1b2130"
ACCENT  = "#7c5cff"
ACCENT2 = "#9678ff"
TEXT    = "#e9ebf4"
MUTED   = "#8a91a8"
DANGER  = "#3a2430"
DANGER2 = "#57303f"

CHUNK_TARGET = 350  # chars per synthesis chunk — small enough to start fast


def split_chunks(text):
    """Split text on sentence boundaries into ~CHUNK_TARGET-char pieces."""
    sentences = re.findall(r"[^.!?\n]+[.!?]*[\s]*", text) or [text]
    chunks, cur = [], ""
    for s in sentences:
        if cur and len(cur) + len(s) > CHUNK_TARGET:
            chunks.append(cur)
            cur = s
        else:
            cur += s
    if cur.strip():
        chunks.append(cur)
    return [c.strip() for c in chunks if c.strip()]


def fmt_time(seconds):
    s = max(0, int(seconds))
    return f"{s // 60}:{s % 60:02d}"


class AudioPlayer:
    """Streams a growing sample buffer to the sound device.

    The audio callback runs on a PortAudio thread and touches only
    lock-guarded numpy state — never tkinter.
    """

    def __init__(self):
        self.lock = threading.Lock()
        self.buf = np.zeros(0, dtype=np.float32)
        self.pos = 0
        self.sr = 24000
        self.done = False       # producer finished appending
        self.playing = False
        self.stream = None

    def start(self, sr):
        self.close()
        with self.lock:
            self.buf = np.zeros(0, dtype=np.float32)
            self.pos = 0
            self.sr = sr
            self.done = False
            self.playing = True
        self.stream = sd.OutputStream(
            samplerate=sr, channels=1, dtype="float32", callback=self._callback)
        self.stream.start()

    def _callback(self, out, frames, _time, _status):
        out.fill(0)
        with self.lock:
            if not self.playing:
                return
            end = min(self.pos + frames, len(self.buf))
            n = end - self.pos
            if n > 0:
                out[:n, 0] = self.buf[self.pos:end]
                self.pos = end
            if self.done and self.pos >= len(self.buf):
                self.playing = False  # finished; stream idles so scrubbing still works

    def append(self, samples):
        with self.lock:
            self.buf = np.concatenate(
                [self.buf, np.asarray(samples, dtype=np.float32)])

    def mark_done(self):
        with self.lock:
            self.done = True

    def seek(self, seconds):
        with self.lock:
            self.pos = int(min(max(seconds, 0) * self.sr, len(self.buf)))

    def skip(self, delta_seconds):
        with self.lock:
            self.pos = int(min(max(self.pos + delta_seconds * self.sr, 0),
                               len(self.buf)))

    def set_playing(self, playing):
        with self.lock:
            self.playing = playing

    @property
    def position(self):
        with self.lock:
            return self.pos / self.sr

    @property
    def duration(self):
        with self.lock:
            return len(self.buf) / self.sr

    def is_finished(self):
        with self.lock:
            return self.done and len(self.buf) > 0 and self.pos >= len(self.buf)

    def is_active(self):
        return self.stream is not None

    def close(self):
        with self.lock:
            self.playing = False
        if self.stream is not None:
            try:
                self.stream.stop()
                self.stream.close()
            except Exception:
                pass
            self.stream = None


class BlurtApp(ctk.CTk):
    def __init__(self):
        super().__init__(fg_color=BG)
        self.title("Blurt")
        self.geometry("780x660")
        self.minsize(600, 500)

        self.kokoro = None
        self.generation = 0          # bumped to cancel in-flight speech
        self.player = AudioPlayer()
        self._scrubbing = False
        self._announced_done = True

        self._build_ui()
        self._bind_keys()
        # workers never touch tk directly (Tcl is not thread-safe) — they push
        # updates into these queues and the main loop polls
        self._status_q = queue.Queue()
        self._progress_q = queue.Queue()   # floats 0..1, or None to hide the bar
        self.after(80, self._poll_status)
        self.after(100, self._poll_transport)
        threading.Thread(target=self._load_model, daemon=True).start()

    def _poll_status(self):
        try:
            while True:
                text, color = self._status_q.get_nowait()
                self.status.configure(text=text, text_color=color)
        except queue.Empty:
            pass
        try:
            while True:
                frac = self._progress_q.get_nowait()
                if frac is None:
                    self.progress.grid_remove()
                else:
                    self.progress.grid()
                    self.progress.set(frac)
        except queue.Empty:
            pass
        self.after(80, self._poll_status)

    def _poll_transport(self):
        p = self.player
        dur, pos = p.duration, p.position
        if not self._scrubbing:
            self.scrub.set(pos / dur if dur > 0 else 0)
        self.time_label.configure(text=f"{fmt_time(pos)} / {fmt_time(dur)}")
        playing = p.is_active() and p.playing and not p.is_finished()
        self.play_btn.configure(text="⏸" if playing else "⏵")
        if p.is_finished() and not self._announced_done:
            self._announced_done = True
            self.set_status("ready", "#7ee0a3")
        self.after(100, self._poll_transport)

    # ---------- UI ----------
    def _build_ui(self):
        self.grid_columnconfigure(0, weight=1)
        self.grid_rowconfigure(1, weight=1)

        header = ctk.CTkFrame(self, fg_color="transparent")
        header.grid(row=0, column=0, sticky="ew", padx=28, pady=(22, 10))
        ctk.CTkLabel(header, text="Blurt", text_color=TEXT,
                     font=ctk.CTkFont(size=30, weight="bold")).pack(side="left")
        ctk.CTkLabel(header, text="  paste it · hear it", text_color=MUTED,
                     font=ctk.CTkFont(size=14)).pack(side="left", pady=(9, 0))
        self.status = ctk.CTkLabel(header, text="warming up…", text_color=MUTED,
                                   font=ctk.CTkFont(size=13))
        self.status.pack(side="right", pady=(9, 0))

        self.textbox = ctk.CTkTextbox(
            self, fg_color=CARD, text_color=TEXT, corner_radius=16,
            border_width=1, border_color=CARD_HI, wrap="word",
            font=ctk.CTkFont(size=16), padx=14, pady=12,
            scrollbar_button_color=CARD_HI, scrollbar_button_hover_color=MUTED)
        self.textbox.grid(row=1, column=0, sticky="nsew", padx=28, pady=(4, 10))
        self.textbox.insert("1.0", "Paste or type anything here, then hit Blurt.")
        self.textbox.bind("<FocusIn>", self._clear_placeholder)
        self._placeholder = True

        # thin bar showing synthesis progress; hidden when idle
        self.progress = ctk.CTkProgressBar(
            self, height=4, corner_radius=2, progress_color=ACCENT,
            fg_color=CARD_HI)
        self.progress.set(0)
        self.progress.grid(row=2, column=0, sticky="ew", padx=28, pady=(0, 8))
        self.progress.grid_remove()

        transport = ctk.CTkFrame(self, fg_color="transparent")
        transport.grid(row=3, column=0, sticky="ew", padx=28, pady=(0, 10))
        transport.grid_columnconfigure(3, weight=1)

        self.play_btn = ctk.CTkButton(
            transport, text="⏵", width=46, height=34, corner_radius=10,
            fg_color=CARD_HI, hover_color=ACCENT, text_color=TEXT,
            font=ctk.CTkFont(size=16), command=self.toggle_play)
        self.play_btn.grid(row=0, column=0)
        ctk.CTkButton(
            transport, text="−10s", width=56, height=34, corner_radius=10,
            fg_color=CARD, hover_color=CARD_HI, text_color=MUTED,
            font=ctk.CTkFont(size=12),
            command=lambda: self.player.skip(-10)).grid(row=0, column=1, padx=(8, 4))
        ctk.CTkButton(
            transport, text="+10s", width=56, height=34, corner_radius=10,
            fg_color=CARD, hover_color=CARD_HI, text_color=MUTED,
            font=ctk.CTkFont(size=12),
            command=lambda: self.player.skip(10)).grid(row=0, column=2, padx=(0, 12))
        self.scrub = ctk.CTkSlider(
            transport, from_=0, to=1, number_of_steps=1000, height=16,
            progress_color=ACCENT, button_color=ACCENT2,
            button_hover_color=ACCENT2, fg_color=CARD_HI)
        self.scrub.set(0)
        self.scrub.grid(row=0, column=3, sticky="ew")
        self.scrub.bind("<ButtonPress-1>", self._begin_scrub)
        self.scrub.bind("<ButtonRelease-1>", self._end_scrub)
        self.time_label = ctk.CTkLabel(
            transport, text="0:00 / 0:00", text_color=MUTED, width=90,
            font=ctk.CTkFont(size=12))
        self.time_label.grid(row=0, column=4, padx=(12, 0))

        controls = ctk.CTkFrame(self, fg_color="transparent")
        controls.grid(row=4, column=0, sticky="ew", padx=28, pady=(0, 8))
        controls.grid_columnconfigure(2, weight=1)

        self.voice_menu = ctk.CTkOptionMenu(
            controls, values=list(VOICES.keys()), width=210, height=34,
            corner_radius=10, fg_color=CARD, button_color=CARD_HI,
            button_hover_color=ACCENT, text_color=TEXT,
            dropdown_fg_color=CARD, dropdown_text_color=TEXT,
            dropdown_hover_color=CARD_HI, font=ctk.CTkFont(size=13))
        self.voice_menu.grid(row=0, column=0, sticky="w")

        speed_wrap = ctk.CTkFrame(controls, fg_color="transparent")
        speed_wrap.grid(row=0, column=1, sticky="w", padx=(18, 0))
        self.speed_label = ctk.CTkLabel(speed_wrap, text="speed 1.0×",
                                        text_color=MUTED, font=ctk.CTkFont(size=12))
        self.speed_label.pack(anchor="w")
        self.speed = ctk.CTkSlider(
            speed_wrap, from_=0.6, to=1.6, number_of_steps=20, width=170,
            progress_color=ACCENT, button_color=ACCENT2,
            button_hover_color=ACCENT2, fg_color=CARD_HI,
            command=lambda v: self.speed_label.configure(text=f"speed {v:.1f}×"))
        self.speed.set(1.0)
        self.speed.pack()

        buttons = ctk.CTkFrame(self, fg_color="transparent")
        buttons.grid(row=5, column=0, sticky="ew", padx=28, pady=(4, 24))
        buttons.grid_columnconfigure(0, weight=1)

        left = ctk.CTkFrame(buttons, fg_color="transparent")
        left.grid(row=0, column=0, sticky="w")
        self.save_btn = ctk.CTkButton(
            left, text="Save WAV…", width=110, height=40, corner_radius=12,
            fg_color=CARD, hover_color=CARD_HI, text_color=MUTED,
            font=ctk.CTkFont(size=13), command=self.save_wav)
        self.save_btn.pack(side="left")
        self.stop_btn = ctk.CTkButton(
            left, text="Stop", width=80, height=40, corner_radius=12,
            fg_color=DANGER, hover_color=DANGER2, text_color="#e8a0b4",
            font=ctk.CTkFont(size=13), command=self.stop)
        self.stop_btn.pack(side="left", padx=(10, 0))

        right = ctk.CTkFrame(buttons, fg_color="transparent")
        right.grid(row=0, column=1, sticky="e")
        self.paste_btn = ctk.CTkButton(
            right, text="Paste & Blurt", width=130, height=40, corner_radius=12,
            fg_color=CARD_HI, hover_color="#242c40", text_color=TEXT,
            font=ctk.CTkFont(size=14), command=self.paste_and_blurt)
        self.paste_btn.pack(side="left", padx=(0, 10))
        self.blurt_btn = ctk.CTkButton(
            right, text="Blurt  ⌘⏎", width=150, height=40, corner_radius=12,
            fg_color=ACCENT, hover_color=ACCENT2, text_color="#ffffff",
            font=ctk.CTkFont(size=15, weight="bold"), command=self.blurt)
        self.blurt_btn.pack(side="left")

    def _bind_keys(self):
        self.bind_all("<Command-Return>", lambda e: (self.blurt(), "break")[1])
        self.bind_all("<Command-period>", lambda e: self.stop())
        self.bind_all("<Command-p>", lambda e: self.toggle_play())
        self.bind_all("<Command-Left>", lambda e: self.player.skip(-10))
        self.bind_all("<Command-Right>", lambda e: self.player.skip(10))

    def _clear_placeholder(self, _event=None):
        if self._placeholder:
            self.textbox.delete("1.0", "end")
            self._placeholder = False

    def set_status(self, text, color=MUTED):
        self._status_q.put((text, color))

    # ---------- engine ----------
    def _load_model(self):
        try:
            from kokoro_onnx import Kokoro
            self.kokoro = Kokoro(MODEL_PATH, VOICES_PATH)
            self.set_status("ready", "#7ee0a3")
        except Exception as exc:  # surface, never crash
            self.set_status(f"engine failed to load: {exc}", "#e08a8a")

    def _current_voice(self):
        vid = VOICES[self.voice_menu.get()]
        lang = "en-gb" if vid.startswith("b") else "en-us"
        return vid, lang

    def _get_text(self):
        if self._placeholder:
            return ""
        return self.textbox.get("1.0", "end").strip()

    # ---------- actions ----------
    def paste_and_blurt(self):
        try:
            clip = self.clipboard_get()
        except tk.TclError:
            self.set_status("clipboard is empty", "#e0c07e")
            return
        self._clear_placeholder()
        self.textbox.delete("1.0", "end")
        self.textbox.insert("1.0", clip)
        self.blurt()

    def blurt(self):
        text = self._get_text()
        if not text:
            self.set_status("nothing to say — paste some text first", "#e0c07e")
            return
        if self.kokoro is None:
            self.set_status("still warming up — one sec…", "#e0c07e")
            return
        self.generation += 1
        gen = self.generation
        self.player.close()
        self._announced_done = False
        voice, lang = self._current_voice()
        speed = round(self.speed.get(), 2)
        threading.Thread(target=self._speak_worker,
                         args=(text, voice, lang, speed, gen), daemon=True).start()

    def _speak_worker(self, text, voice, lang, speed, gen):
        chunks = split_chunks(text)
        try:
            self._progress_q.put(0.0)
            for i, chunk in enumerate(chunks):
                if gen != self.generation:
                    return
                self.set_status(
                    f"generating…  {i + 1}/{len(chunks)}", ACCENT2)
                samples, sr = self.kokoro.create(
                    chunk, voice=voice, speed=speed, lang=lang)
                if gen != self.generation:
                    return
                if i == 0:
                    self.player.start(sr)   # playback begins on the first chunk
                self.player.append(samples)
                self._progress_q.put((i + 1) / len(chunks))
            if gen == self.generation:
                self.player.mark_done()
                self.set_status("speaking", "#7ee0a3")
        except Exception as exc:
            self.set_status(f"error: {exc}", "#e08a8a")
        finally:
            self._progress_q.put(None)

    # ---------- transport ----------
    def toggle_play(self):
        p = self.player
        if not p.is_active():
            self.blurt()          # nothing loaded yet — treat play as Blurt
            return
        if p.is_finished():
            p.seek(0)             # replay from the top
            p.set_playing(True)
            self._announced_done = False
        else:
            p.set_playing(not p.playing)

    def _begin_scrub(self, _event=None):
        self._scrubbing = True

    def _end_scrub(self, _event=None):
        self._scrubbing = False
        dur = self.player.duration
        if dur > 0:
            self.player.seek(self.scrub.get() * dur)
            if self.player.is_active():
                self.player.set_playing(True)
                self._announced_done = False

    def stop(self):
        self.generation += 1
        self.player.close()
        self._announced_done = True
        self._progress_q.put(None)
        self.set_status("stopped", MUTED)

    def save_wav(self):
        text = self._get_text()
        if not text:
            self.set_status("nothing to save — paste some text first", "#e0c07e")
            return
        if self.kokoro is None:
            self.set_status("still warming up — one sec…", "#e0c07e")
            return
        path = filedialog.asksaveasfilename(
            defaultextension=".wav", initialfile="blurt.wav",
            filetypes=[("WAV audio", "*.wav")])
        if not path:
            return
        voice, lang = self._current_voice()
        speed = round(self.speed.get(), 2)

        def worker():
            try:
                import numpy as np
                import soundfile as sf
                self.set_status("rendering to file…", ACCENT2)
                parts, sr = [], 24000
                for chunk in split_chunks(text):
                    samples, sr = self.kokoro.create(
                        chunk, voice=voice, speed=speed, lang=lang)
                    parts.append(samples)
                sf.write(path, np.concatenate(parts), sr)
                self.set_status(f"saved  {os.path.basename(path)}", "#7ee0a3")
            except Exception as exc:
                self.set_status(f"error: {exc}", "#e08a8a")

        threading.Thread(target=worker, daemon=True).start()


if __name__ == "__main__":
    ctk.set_appearance_mode("dark")
    app = BlurtApp()
    app.mainloop()
PYEOF
ok "GUI installed"

# ----- 5. App icon ----------------------------------------------------------
step "Generating the app icon"
ICON_DIR="$(mktemp -d)"
"$VENV/bin/python" - "$ICON_DIR/blurt_1024.png" <<'ICONEOF'
import sys
from PIL import Image, ImageDraw

SIZE = 1024
img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))

# vertical gradient tile, masked to a rounded square (Big Sur style margins)
top, bottom = (124, 92, 255), (219, 39, 119)
grad = Image.new("RGB", (1, SIZE))
for y in range(SIZE):
    t = y / (SIZE - 1)
    grad.putpixel((0, y), tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
grad = grad.resize((SIZE, SIZE))

margin, radius = 90, 210
mask = Image.new("L", (SIZE, SIZE), 0)
ImageDraw.Draw(mask).rounded_rectangle(
    (margin, margin, SIZE - margin, SIZE - margin), radius=radius, fill=255)
img.paste(grad, (0, 0), mask)

# waveform bars
draw = ImageDraw.Draw(img)
heights = [0.26, 0.46, 0.68, 0.46, 0.26]
bar_w, gap = 74, 44
total = len(heights) * bar_w + (len(heights) - 1) * gap
x = (SIZE - total) // 2
cy = SIZE // 2
for h in heights:
    half = int(h * (SIZE - 2 * margin) / 2)
    draw.rounded_rectangle((x, cy - half, x + bar_w, cy + half),
                           radius=bar_w // 2, fill=(255, 255, 255, 235))
    x += bar_w + gap

img.save(sys.argv[1])
ICONEOF

ICONSET="$ICON_DIR/Blurt.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$ICON_DIR/blurt_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z "$d" "$d" "$ICON_DIR/blurt_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$ICON_DIR/Blurt.icns"
ok "Icon rendered"

# ----- 6. App bundle --------------------------------------------------------
step "Registering Blurt.app in ~/Applications"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$ICON_DIR/Blurt.icns" "$APP_BUNDLE/Contents/Resources/Blurt.icns"
rm -rf "$ICON_DIR"

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>            <string>Blurt</string>
  <key>CFBundleDisplayName</key>     <string>Blurt</string>
  <key>CFBundleIdentifier</key>      <string>app.blurt.tts</string>
  <key>CFBundleVersion</key>         <string>1.0</string>
  <key>CFBundleShortVersionString</key> <string>1.0</string>
  <key>CFBundlePackageType</key>     <string>APPL</string>
  <key>CFBundleExecutable</key>      <string>Blurt</string>
  <key>CFBundleIconFile</key>        <string>Blurt</string>
  <key>NSHighResolutionCapable</key> <true/>
  <key>LSMinimumSystemVersion</key>  <string>11.0</string>
</dict>
</plist>
PLIST

# symlink the venv python inside the bundle so macOS attributes the running
# process (dock icon / name) to Blurt rather than a stray "Python"
ln -sf "$VENV/bin/python3" "$APP_BUNDLE/Contents/MacOS/BlurtPython"

# a symlinked python can't auto-detect its venv or Tcl/Tk libs, so resolve the
# real install now and bake the paths into the launcher
PYREAL="$("$VENV/bin/python" -c 'import os,sys;print(os.path.realpath(sys.executable))')"
PYBASE="$(dirname "$(dirname "$PYREAL")")"
TCL_DIR=""; TK_DIR=""
for d in "$PYBASE/lib"/tcl[0-9]*; do [[ -f "$d/init.tcl" ]] && TCL_DIR="$d"; done
for d in "$PYBASE/lib"/tk[0-9]*;  do [[ -d "$d" ]] && TK_DIR="$d"; done
SITE_PKGS="$("$VENV/bin/python" -c 'import site;print(site.getsitepackages()[0])')"

cat > "$APP_BUNDLE/Contents/MacOS/Blurt" <<LAUNCH
#!/bin/bash
APP_HOME="\$HOME/Library/Application Support/Blurt"
export PYTHONPATH="$SITE_PKGS"
[[ -n "$TCL_DIR" ]] && export TCL_LIBRARY="$TCL_DIR"
[[ -n "$TK_DIR"  ]] && export TK_LIBRARY="$TK_DIR"
PY="\$(dirname "\$0")/BlurtPython"
[[ -x "\$PY" ]] || { PY="\$APP_HOME/venv/bin/python3"; unset PYTHONPATH TCL_LIBRARY TK_LIBRARY; }
exec "\$PY" "\$APP_HOME/blurt_app.py"
LAUNCH
chmod +x "$APP_BUNDLE/Contents/MacOS/Blurt"
xattr -dr com.apple.quarantine "$APP_BUNDLE" 2>/dev/null || true
ok "Blurt.app created"

# ----- 7. Smoke test --------------------------------------------------------
step "Testing the whole pipeline (loading model + speaking)"
SMOKE_WAV="$(mktemp -t blurt_smoke).wav"
"$VENV/bin/python" - "$MODELS" "$SMOKE_WAV" <<'SMOKE'
import sys
import customtkinter, tkinter, sounddevice, soundfile as sf
from kokoro_onnx import Kokoro
models, out = sys.argv[1], sys.argv[2]
k = Kokoro(f"{models}/kokoro-v1.0.onnx", f"{models}/voices-v1.0.bin")
samples, sr = k.create("Blurt is ready.", voice="af_heart", speed=1.0, lang="en-us")
sf.write(out, samples, sr)
SMOKE
afplay "$SMOKE_WAV" 2>/dev/null || true
rm -f "$SMOKE_WAV"
ok "Kokoro spoke — everything works"

# ----- done -----------------------------------------------------------------
printf '\n%s🎉 Blurt is installed!%s\n\n' "${GRN}${BOLD}" "$RST"
printf '  Launch it any time:  %sSpotlight → “Blurt”%s   (or ~/Applications/Blurt.app)\n' "$BOLD" "$RST"
printf '  Inside the app:      paste text → %s⌘⏎%s speak · ⌘P play/pause · ⌘←/→ skip 10s · ⌘. stop\n\n' "$BOLD" "$RST"
open "$APP_BUNDLE"
