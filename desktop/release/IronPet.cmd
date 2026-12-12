@echo off
rem Starts the ironpet host if it is not running, then the desktop app. Double-click this file.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0IronPet.ps1" %*
