@echo off
rem Builds EvniaKvm.exe with the C# compiler that ships with Windows.
cd /d "%~dp0"
"%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:winexe /platform:x64 /out:EvniaKvm.exe /r:System.Windows.Forms.dll Program.cs EvniaDdc.cs HotkeySequence.cs Watchdog.cs Peer.cs SecureLink.cs Glide.cs Replay.cs HookCheck.cs
