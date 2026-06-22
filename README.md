# VoiceBar 🎙️

A minimal macOS voice-to-text bar that appears automatically when you focus a text field. Powered by local Whisper — no API key, no internet, no data leaves your machine.

## Demo
(GIF coming soon)

## Features
- 🔒 Fully local — uses whisper.cpp, zero network calls
- 👁️ Auto-shows when you focus any text field (Terminal, browser, editor)
- ⌥Space or click the pill to start/stop recording
- 📋 Pastes transcribed text directly into the active field
- 🚀 Auto-starts on login via launchd, no terminal needed
- 🎨 Ultra-minimal floating pill UI — feels native to macOS

## Requirements
- macOS 12+
- Homebrew
- whisper.cpp with base.en model

## Installation

### 1. Install dependencies
```bash
brew install sox cmake
```

### 2. Build whisper.cpp
```bash
cd ~ && git clone https://github.com/ggerganov/whisper.cpp.git
cd whisper.cpp
cmake -B build && cmake --build build --config Release -j$(sysctl -n hw.logicalcpu)
bash ./models/download-ggml-model.sh base.en
```

### 3. Clone and build VoiceBar
```bash
git clone https://github.com/leventtcaan/voicebar.git
cd voicebar/VoiceBar
make build
```

### 4. Grant permissions
Run VoiceBar once manually — macOS will prompt for Accessibility access:
```bash
open VoiceBar.app
```
Go to System Settings → Privacy & Security → Accessibility → enable VoiceBar.

### 5. Set up auto-start
```bash
cp com.voicebar.app.plist ~/Library/LaunchAgents/
launchctl load ~/Library/LaunchAgents/com.voicebar.app.plist
```

## Usage
- Focus any text field → pill appears at bottom center of screen
- Press **⌥Space** or **click the pill** to start recording
- Speak, then press **⌥Space** or **click again** to stop
- Transcribed text is pasted automatically

## How it works
VoiceBar uses the macOS Accessibility API to detect when you focus a text-capable UI element. When detected, a minimal pill-shaped overlay appears. On hotkey or click, it records audio via sox, runs it through whisper.cpp locally, and pastes the result using CGEvent.

## Privacy
All audio processing happens on your machine. No audio is sent anywhere. No account required.

## License
MIT
