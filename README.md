# Gemini AI Studio – Interactive Runner

A **zero-dependency, single-file Windows batch + PowerShell runner** for interacting with Gemini models straight from your terminal. Built for multi-file code workflows, continuous chat sessions, live SSE streaming, and free-tier quota protection—with no Python, Node.js, or external packages required.

---

## ✨ Key Features

- **Zero-Setup Single-File Architecture:** Runs natively on Windows via a single `.bat` script with embedded PowerShell in STA mode.
- **Native Drag-and-Drop & Multi-File Packing:** Drag and drop files or folders directly onto the console (or use the Windows File Picker). Automatically filters supported code/text files (`.cs`, `.py`, `.js`, `.ts`, `.shader`, `.hlsl`, `.cpp`, `.json`, `.md`, `.bat`, `.ps1`, and more) and packs them into structured `<file path="...">` context blocks.
- **Automatic Full-File Extraction:** Detects complete `<file path="...">` outputs in Gemini's response and writes them directly to disk inside `<ScriptName>_Output\<SessionId>\Output\`, while keeping inline snippets cleanly formatted inside `response.txt`.
- **Resumable Multi-Turn Sessions:** Automatically organizes every session with `meta.json`, `Input\prompt.txt` (plus copies of attached input files), and `Output\response.txt`. Browse recent runs, inspect past prompts/responses, and continue conversations seamlessly.
- **Live SSE Streaming & Instant `ESC` Cancel:** Streams reasoning progress and responses in real time over Server-Sent Events (SSE). Press `ESC` at any moment to abort locally and send a server-side cancellation request without charging your quota.
- **Free-Tier Quota & Rate-Limit Guardrails:** Tracks per-key daily requests (RPD) and rolling 60-second usage (RPM/TPM) in `quota_tracker.json`, auto-pauses when approaching limits, backs off with jitter on transient errors, and lets you swap models or API keys on the fly.
- **Built-In Safety Guardrails:** Blocks execution inside `C:\Windows\System32`, prevents attaching the runner `.bat` itself (to protect your saved API key), and validates output file paths against directory traversal.

---

## 🚀 Quick Start

1. **Download** `Gemini_AI_Studio.bat` and place it in any user folder (e.g., `C:\Tools\GeminiStudio\`).
2. **Double-click** `Gemini_AI_Studio.bat` to launch.
3. **Enter your API Key** when prompted on first launch—it saves permanently inside the `.bat` file (or press `[K]` anytime in the menus to swap keys).
4. **Choose your Session, Model, and Thinking Level** (`low`, `medium`, or `high`).
5. **Attach Code Files** by dragging & dropping files/folders onto the terminal or pressing `1` to open the Windows File Picker.
6. **Enter your Prompt** (supports multiline pastes—type `END` on a new line to submit, or place a `prompt.txt` in the root folder to auto-load).
7. **Watch Live Output & Extract Files:** Complete generated files are saved automatically to `Gemini_AI_Studio_Output\<SessionId>\Output\`.

---

## 📂 Output Directory Structure

```text
Gemini_AI_Studio_Output/
├── quota_tracker.json              # Per-key daily RPD & rolling 60s RPM/TPM usage
└── <SessionId>/
    ├── meta.json                   # Timestamp, model, title, and turn counter
    ├── Input/
    │   ├── prompt.txt              # User prompt + attached file manifest
    │   └── <attached_files...>     # Snapshot copies of attached input files
    └── Output/
        ├── response.txt            # Full formatted response + inline snippets
        └── <extracted_files...>    # Complete generated/modified source files
```

---

## 🛠️ Supported File Extensions

`.cs`, `.txt`, `.json`, `.xml`, `.shader`, `.md`, `.py`, `.js`, `.ts`, `.html`, `.css`, `.cpp`, `.h`, `.cginc`, `.hlsl`, `.bat`, `.ps1`

---

## 🔒 Security Note

Your Gemini API key is stored locally inside `Gemini_AI_Studio.bat` when configured via the setup prompt. **Never commit your configured `.bat` file with a live API key to a public repository.**
