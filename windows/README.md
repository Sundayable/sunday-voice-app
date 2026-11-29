# Sunday Voice for Windows

Build a Windows 11 x64 installer with the .NET 10 SDK and PowerShell.

```powershell
./windows/build.ps1
```

The build runs the test suite before publishing the self-contained app. It downloads the pinned NSIS archive when needed. The installer and SHA-256 file appear in `windows/out/`. Pass `-SkipInstaller` to build without packaging, or `-MakeNsis` to use a local copy of NSIS.

The local engine uses Whisper.net and the multilingual Whisper base model. The app downloads and verifies the model on first launch. Cloud dictation uses the production Sunday Voice service and an eligible account. The tray menu and Settings → General offer manual checks for newer Windows betas.
