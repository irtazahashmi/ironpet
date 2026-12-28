@echo off
rem Starts the desktop app, which starts the ironpet host itself. Double-click this file.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0IronPet.ps1" %*
