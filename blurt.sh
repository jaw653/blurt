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
"""Blurt — paste text, hear it. Local Kokoro TTS in a calm, minimal GUI."""
import os
import queue
import re
import threading
import tkinter as tk
import tkinter.font as tkfont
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

# ---- palette: paper background, white cards, mint accent -------------------
BG          = "#F7F8F7"   # main window — soft paper
CARD        = "#FFFFFF"
PANEL       = "#FBFBFA"
BORDER      = "#E7EBE8"
ACCENT      = "#5BC89A"
ACCENT_HOV  = "#69D7A7"
ACCENT_PRS  = "#46B988"
TEXT        = "#1E2328"
MUTED       = "#6F7B75"
PLACEHOLDER = "#9DA7A2"
SUCCESS     = "#44B67A"
TRACK       = "#DFE5E2"
MINT_TINT   = "#EAF7F1"   # light mint fill (pills, secondary hover)
STOP_BG     = "#FFF1EF"
STOP_BORDER = "#FFD5CF"
STOP_TEXT   = "#D45A48"

# status pill styles: kind -> (pill bg, dot color, text color)
STATUS_STYLES = {
    "ok":    (MINT_TINT, SUCCESS, "#1E7A4F"),
    "busy":  ("#EFF3F1", ACCENT, MUTED),
    "warn":  ("#FDF6E7", "#E0A93E", "#8A6A1F"),
    "err":   (STOP_BG, STOP_TEXT, STOP_TEXT),
    "muted": ("#F1F3F1", PLACEHOLDER, MUTED),
}

PLACEHOLDER_TEXT = "Paste text here...\n\nSupports markdown, articles, emails..."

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
        self.geometry("840x820")
        self.minsize(700, 660)

        self.kokoro = None
        self.generation = 0          # bumped to cancel in-flight speech
        self.player = AudioPlayer()
        self._scrubbing = False
        self._announced_done = True

        # prefer the system UI font; fall back gracefully
        available = set(tkfont.families())
        self.font_family = next(
            (f for f in ("SF Pro Display", "SF Pro Text", "Inter",
                         "Helvetica Neue") if f in available),
            "Helvetica Neue")

        self._build_ui()
        self._bind_keys()
        # workers never touch tk directly (Tcl is not thread-safe) — they push
        # updates into these queues and the main loop polls
        self._status_q = queue.Queue()
        self._progress_q = queue.Queue()   # floats 0..1, or None to hide the bar
        self.after(80, self._poll_status)
        self.after(100, self._poll_transport)
        self.after(300, self._poll_counter)
        threading.Thread(target=self._load_model, daemon=True).start()

    def font(self, size, bold=False):
        return ctk.CTkFont(family=self.font_family, size=size,
                           weight="bold" if bold else "normal")

    # ---------- polls (main thread only) ----------
    def _poll_status(self):
        try:
            while True:
                text, kind = self._status_q.get_nowait()
                bg, dot, fg = STATUS_STYLES.get(kind, STATUS_STYLES["muted"])
                self.status_pill.configure(fg_color=bg)
                self.status_dot.configure(text_color=dot, fg_color=bg)
                self.status_text.configure(text=text, text_color=fg, fg_color=bg)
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
            self.set_status("Ready", "ok")
        self.after(100, self._poll_transport)

    def _poll_counter(self):
        n = 0 if self._placeholder else len(
            self.textbox.get("1.0", "end-1c"))
        self.char_counter.configure(
            text=f"{n:,} characters" if n else "")
        self.after(300, self._poll_counter)

    # ---------- UI ----------
    def _card(self, parent, **kwargs):
        return ctk.CTkFrame(parent, fg_color=CARD, corner_radius=22,
                            border_width=1, border_color=BORDER, **kwargs)

    def _secondary_btn(self, parent, text, command, width=110, height=44):
        return ctk.CTkButton(
            parent, text=text, width=width, height=height, corner_radius=18,
            fg_color=CARD, hover_color=MINT_TINT, text_color=TEXT,
            border_width=1, border_color=BORDER,
            font=self.font(13), command=command)

    def _build_ui(self):
        self.grid_columnconfigure(0, weight=1)
        self.grid_rowconfigure(1, weight=1)

        # ---- header: logo left, status pill right ----
        header = ctk.CTkFrame(self, fg_color="transparent")
        header.grid(row=0, column=0, sticky="ew", padx=32, pady=(26, 16))
        try:
            from PIL import Image as PILImage
            _m = PILImage.open(
                os.path.join(APP_HOME, "mascot.png")).convert("RGBA")
            self._mascot = ctk.CTkImage(
                light_image=_m, size=(40, int(40 * _m.height / _m.width)))
            ctk.CTkLabel(header, image=self._mascot, text="").pack(
                side="left", padx=(0, 12))
        except Exception:
            pass  # mascot is decorative — never block launch on it
        ctk.CTkLabel(header, text="Blurt", text_color=TEXT,
                     font=self.font(26, bold=True)).pack(side="left")
        ctk.CTkLabel(header, text="   paste it · hear it", text_color=PLACEHOLDER,
                     font=self.font(13)).pack(side="left", pady=(6, 0))

        self.status_pill = ctk.CTkFrame(header, fg_color="#F1F3F1",
                                        corner_radius=14, height=28)
        self.status_pill.pack(side="right", pady=(2, 0))
        self.status_dot = ctk.CTkLabel(self.status_pill, text="●", width=10,
                                       text_color=PLACEHOLDER,
                                       fg_color="#F1F3F1", font=self.font(9))
        self.status_dot.pack(side="left", padx=(12, 5), pady=4)
        self.status_text = ctk.CTkLabel(self.status_pill, text="Warming up…",
                                        text_color=MUTED, fg_color="#F1F3F1",
                                        font=self.font(12))
        self.status_text.pack(side="left", padx=(0, 13), pady=4)

        # ---- text card ----
        text_card = self._card(self)
        text_card.grid(row=1, column=0, sticky="nsew", padx=32, pady=(0, 20))
        text_card.grid_columnconfigure(0, weight=1)
        text_card.grid_rowconfigure(0, weight=1)
        self.textbox = ctk.CTkTextbox(
            text_card, fg_color=CARD, text_color=PLACEHOLDER, corner_radius=20,
            border_width=0, wrap="word", font=self.font(16),
            padx=10, pady=8,
            scrollbar_button_color=TRACK, scrollbar_button_hover_color=PLACEHOLDER)
        self.textbox.grid(row=0, column=0, sticky="nsew", padx=14, pady=(14, 2))
        self.textbox.insert("1.0", PLACEHOLDER_TEXT)
        self.textbox.bind("<FocusIn>", self._clear_placeholder)
        self._placeholder = True
        self.char_counter = ctk.CTkLabel(text_card, text="",
                                         text_color=PLACEHOLDER,
                                         font=self.font(11))
        self.char_counter.grid(row=1, column=0, sticky="e", padx=24, pady=(0, 10))

        # ---- playback card ----
        playback = self._card(self)
        playback.grid(row=2, column=0, sticky="ew", padx=32, pady=(0, 20))
        playback.grid_columnconfigure(3, weight=1)

        # thin mint bar showing synthesis progress; hidden when idle
        self.progress = ctk.CTkProgressBar(
            playback, height=4, corner_radius=2, progress_color=ACCENT,
            fg_color=BORDER)
        self.progress.set(0)
        self.progress.grid(row=0, column=0, columnspan=5, sticky="ew",
                           padx=24, pady=(16, 0))
        self.progress.grid_remove()

        self.play_btn = ctk.CTkButton(
            playback, text="⏵", width=60, height=60, corner_radius=30,
            fg_color=ACCENT, hover_color=ACCENT_HOV, text_color="#FFFFFF",
            font=self.font(22), command=self.toggle_play)
        self.play_btn.grid(row=1, column=0, padx=(24, 14), pady=20)

        self._secondary_btn(playback, "−10s", lambda: self.player.skip(-10),
                            width=58, height=36).grid(row=1, column=1, padx=(0, 6))
        self._secondary_btn(playback, "+10s", lambda: self.player.skip(10),
                            width=58, height=36).grid(row=1, column=2, padx=(0, 16))

        self.scrub = ctk.CTkSlider(
            playback, from_=0, to=1, number_of_steps=1000, height=14,
            progress_color=ACCENT, button_color="#FFFFFF",
            button_hover_color="#FFFFFF", fg_color=TRACK,
            border_width=0)
        self.scrub.set(0)
        self.scrub.grid(row=1, column=3, sticky="ew")
        self.scrub.bind("<ButtonPress-1>", self._begin_scrub)
        self.scrub.bind("<ButtonRelease-1>", self._end_scrub)
        self.time_label = ctk.CTkLabel(
            playback, text="0:00 / 0:00", text_color=MUTED, width=86,
            font=self.font(12))
        self.time_label.grid(row=1, column=4, padx=(14, 24))

        # ---- voice card + speed card ----
        settings = ctk.CTkFrame(self, fg_color="transparent")
        settings.grid(row=3, column=0, sticky="ew", padx=32, pady=(0, 20))
        settings.grid_columnconfigure((0, 1), weight=1, uniform="settings")

        voice_card = self._card(settings)
        voice_card.grid(row=0, column=0, sticky="nsew", padx=(0, 10))
        ctk.CTkLabel(voice_card, text="VOICE", text_color=PLACEHOLDER,
                     font=self.font(11)).pack(anchor="w", padx=24, pady=(18, 6))
        voice_row = ctk.CTkFrame(voice_card, fg_color=PANEL, corner_radius=18,
                                 border_width=1, border_color=BORDER, height=48)
        voice_row.pack(fill="x", padx=24, pady=(0, 20))
        ctk.CTkLabel(voice_row, text="♡", text_color=ACCENT,
                     font=self.font(16)).pack(side="left", padx=(16, 2))
        self.voice_menu = ctk.CTkOptionMenu(
            voice_row, values=list(VOICES.keys()), height=44,
            corner_radius=18, fg_color=PANEL, button_color=PANEL,
            button_hover_color=MINT_TINT, text_color=TEXT,
            dropdown_fg_color=CARD, dropdown_text_color=TEXT,
            dropdown_hover_color=MINT_TINT, font=self.font(14),
            dynamic_resizing=False)
        self.voice_menu.pack(side="left", fill="x", expand=True,
                             padx=(0, 4), pady=2)

        speed_card = self._card(settings)
        speed_card.grid(row=0, column=1, sticky="nsew", padx=(10, 0))
        ctk.CTkLabel(speed_card, text="SPEED", text_color=PLACEHOLDER,
                     font=self.font(11)).pack(anchor="w", padx=24, pady=(18, 0))
        self.speed_label = ctk.CTkLabel(speed_card, text="1.0×",
                                        text_color=TEXT, font=self.font(24))
        self.speed_label.pack(anchor="w", padx=24)
        self.speed = ctk.CTkSlider(
            speed_card, from_=0.6, to=1.6, number_of_steps=20, height=14,
            progress_color=ACCENT, button_color="#FFFFFF",
            button_hover_color="#FFFFFF", fg_color=TRACK,
            command=lambda v: self.speed_label.configure(text=f"{v:.1f}×"))
        self.speed.set(1.0)
        self.speed.pack(fill="x", padx=24, pady=(6, 22))

        # ---- action row: Save · Stop · Paste · Blurt ----
        actions = ctk.CTkFrame(self, fg_color="transparent")
        actions.grid(row=4, column=0, sticky="ew", padx=32, pady=(0, 28))
        actions.grid_columnconfigure(2, weight=1)

        self.save_btn = self._secondary_btn(actions, "Save WAV…", self.save_wav)
        self.save_btn.grid(row=0, column=0, padx=(0, 16))
        self.stop_btn = ctk.CTkButton(
            actions, text="Stop", width=90, height=44, corner_radius=18,
            fg_color=STOP_BG, hover_color="#FFE4E0", text_color=STOP_TEXT,
            border_width=1, border_color=STOP_BORDER,
            font=self.font(13), command=self.stop)
        self.stop_btn.grid(row=0, column=1)
        self.paste_btn = self._secondary_btn(actions, "Paste & Blurt",
                                             self.paste_and_blurt, width=130)
        self.paste_btn.grid(row=0, column=3, padx=(0, 16))
        self.blurt_btn = ctk.CTkButton(
            actions, text="Blurt  ⌘⏎", width=160, height=48, corner_radius=18,
            fg_color=ACCENT, hover_color=ACCENT_HOV, text_color="#FFFFFF",
            font=self.font(15), command=self.blurt)
        self.blurt_btn.grid(row=0, column=4)

    def _bind_keys(self):
        self.bind_all("<Command-Return>", lambda e: (self.blurt(), "break")[1])
        self.bind_all("<Command-period>", lambda e: self.stop())
        self.bind_all("<Command-p>", lambda e: self.toggle_play())
        self.bind_all("<Command-Left>", lambda e: self.player.skip(-10))
        self.bind_all("<Command-Right>", lambda e: self.player.skip(10))

    def _clear_placeholder(self, _event=None):
        if self._placeholder:
            self.textbox.delete("1.0", "end")
            self.textbox.configure(text_color=TEXT)
            self._placeholder = False

    def set_status(self, text, kind="muted"):
        self._status_q.put((text, kind))

    # ---------- engine ----------
    def _load_model(self):
        try:
            from kokoro_onnx import Kokoro
            self.kokoro = Kokoro(MODEL_PATH, VOICES_PATH)
            self.set_status("Ready", "ok")
        except Exception as exc:  # surface, never crash
            self.set_status(f"Engine failed to load: {exc}", "err")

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
            self.set_status("Clipboard is empty", "warn")
            return
        self._clear_placeholder()
        self.textbox.delete("1.0", "end")
        self.textbox.insert("1.0", clip)
        self.blurt()

    def blurt(self):
        text = self._get_text()
        if not text:
            self.set_status("Paste some text first", "warn")
            return
        if self.kokoro is None:
            self.set_status("Still warming up — one sec…", "warn")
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
                    f"Generating  {i + 1} / {len(chunks)}", "busy")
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
                self.set_status("Speaking", "ok")
        except Exception as exc:
            self.set_status(f"Error: {exc}", "err")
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
        self.set_status("Stopped", "muted")

    def save_wav(self):
        text = self._get_text()
        if not text:
            self.set_status("Paste some text first", "warn")
            return
        if self.kokoro is None:
            self.set_status("Still warming up — one sec…", "warn")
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
                import soundfile as sf
                self.set_status("Rendering to file…", "busy")
                parts, sr = [], 24000
                for chunk in split_chunks(text):
                    samples, sr = self.kokoro.create(
                        chunk, voice=voice, speed=speed, lang=lang)
                    parts.append(samples)
                sf.write(path, np.concatenate(parts), sr)
                self.set_status(f"Saved  {os.path.basename(path)}", "ok")
            except Exception as exc:
                self.set_status(f"Error: {exc}", "err")

        threading.Thread(target=worker, daemon=True).start()


if __name__ == "__main__":
    ctk.set_appearance_mode("light")
    app = BlurtApp()
    app.mainloop()
PYEOF
ok "GUI installed"

# ----- 5. Blurt the mascot --------------------------------------------------
step "Installing Blurt the mascot"
"$VENV/bin/python" - "$APP_HOME/mascot.png" <<'MASCOTEOF'
import base64, sys
B64 = """
iVBORw0KGgoAAAANSUhEUgAAATUAAAFYCAMAAAAFq5uyAAACQFBMVEVNt5gAAAAIRjUMZ1ADJCQm
l3sEOCsKWUUMc1tMqY0Oe2MWhWs1pIcBGRUsiHApnIFVm4MAJhcCHSGS2LZqxahjuptVhnMGUT0s
emUvWExYvaBjhncAAwFQlX1lu6Ick3coaFZjpI1PeGxYwqRwmImnxrvk5+hGWFBlwJ0pcl2a48Sz
y8OKo5owTERlenInRjrN2NOy1cjH5Npui4EAMhxLY1uFm5I8sJF507Wk5MqXtaunt7FSamKWqqMX
TUCa3cGW4b3Gy8zc4uPw9fZbwJ6jq6qg3LwroH6VxrQiPDMenYAybmHg4N7b3+ODi4yu8tlBR0Vb
j4BFcF8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACFlFoaAAAAwHRS
TlP/AP//////////////////////////////////////////////////////////////////////
/////////////////////////////////////wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB1CNObAAAqoklEQVR42u2diWLayLKGZQmtgIQwILEaY2cS
kjiOYzuTxFnmzMw5s5y7v//D3N67WgtIIAHGrsliJxMjPv/VXV1dXa2dHKiNh8O5tKEw/ieGbQ+H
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
DxzKidsokYspAAAAAElFTkSuQmCC
"""
open(sys.argv[1], "wb").write(base64.b64decode(B64))
MASCOTEOF
ok "Mascot installed"

# ----- 6. App icon ----------------------------------------------------------
step "Generating the app icon"
ICON_DIR="$(mktemp -d)"
"$VENV/bin/python" - "$ICON_DIR/blurt_1024.png" "$APP_HOME/mascot.png" <<'ICONEOF'
import sys
from PIL import Image, ImageDraw, ImageFilter

SIZE = 1024
out, mascot_path = sys.argv[1], sys.argv[2]
img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))

# vertical mint gradient, full-bleed to the icon's edges
top, bottom = (111, 217, 175), (70, 185, 136)
grad = Image.new("RGB", (1, SIZE))
for y in range(SIZE):
    t = y / (SIZE - 1)
    grad.putpixel((0, y), tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
grad = grad.resize((SIZE, SIZE))

radius = 228
mask = Image.new("L", (SIZE, SIZE), 0)
ImageDraw.Draw(mask).rounded_rectangle(
    (0, 0, SIZE, SIZE), radius=radius, fill=255)
img.paste(grad, (0, 0), mask)

# soft halo so Blurt (the mascot) pops off the mint
halo = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
ImageDraw.Draw(halo).ellipse((212, 232, 812, 832), fill=(255, 255, 255, 80))
halo = halo.filter(ImageFilter.GaussianBlur(70))
img = Image.alpha_composite(img, halo)

# integer nearest-neighbor scale keeps the pixel art crisp
mascot = Image.open(mascot_path).convert("RGBA")
scale = 2
m = mascot.resize((mascot.width * scale, mascot.height * scale), Image.NEAREST)
img.alpha_composite(m, ((SIZE - m.width) // 2, (SIZE - m.height) // 2 + 24))

img.save(out)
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

# ----- 7. App bundle --------------------------------------------------------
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

# ----- 8. Smoke test --------------------------------------------------------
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
