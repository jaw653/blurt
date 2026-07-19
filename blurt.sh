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

# ----- 5. App icon ----------------------------------------------------------
step "Generating the app icon"
ICON_DIR="$(mktemp -d)"
"$VENV/bin/python" - "$ICON_DIR/blurt_1024.png" <<'ICONEOF'
import sys
from PIL import Image, ImageDraw

SIZE = 1024
img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))

# vertical gradient tile, masked to a rounded square (Big Sur style margins)
top, bottom = (111, 217, 175), (70, 185, 136)
grad = Image.new("RGB", (1, SIZE))
for y in range(SIZE):
    t = y / (SIZE - 1)
    grad.putpixel((0, y), tuple(int(a + (b - a) * t) for a, b in zip(top, bottom)))
grad = grad.resize((SIZE, SIZE))

# full-bleed: the mint gradient stretches to the icon's edges
radius = 228
mask = Image.new("L", (SIZE, SIZE), 0)
ImageDraw.Draw(mask).rounded_rectangle(
    (0, 0, SIZE, SIZE), radius=radius, fill=255)
img.paste(grad, (0, 0), mask)

# waveform bars
draw = ImageDraw.Draw(img)
heights = [0.26, 0.46, 0.68, 0.46, 0.26]
bar_w, gap = 74, 44
total = len(heights) * bar_w + (len(heights) - 1) * gap
x = (SIZE - total) // 2
cy = SIZE // 2
inner = 180  # keeps the bars comfortably inside the full-bleed square
for h in heights:
    half = int(h * (SIZE - 2 * inner) / 2)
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
