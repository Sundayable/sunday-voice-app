# Sunday Voice for Windows

Build a Windows 11 x64 installer with the .NET 10 SDK and PowerShell.

```powershell
./windows/build.ps1
```

The build runs the test suite before publishing the self-contained app. It downloads the pinned NSIS archive when needed. The installer and SHA-256 file appear in `windows/out/`. Pass `-SkipInstaller` to build without packaging, or `-MakeNsis` to use a local copy of NSIS.

The local engine defaults to Whisper.net (multilingual Whisper base, or Whisper large-v3-turbo on a discrete Vulkan GPU). Settings → General also offers an opt-in Beta engine powered by Cohere Transcribe 2 Nano (Q8_0 GGUF, Apache 2.0) over CrispASR (MIT, C# P/Invoke, Vulkan with automatic CPU fallback), with explicit SHA-256 verified downloads and automatic fallback to Whisper. Cloud dictation uses the production Sunday Voice service and an eligible account. The tray menu and Settings → General offer manual checks for newer Windows betas.
