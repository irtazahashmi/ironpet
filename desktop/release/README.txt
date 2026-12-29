ironpet for Windows (unsigned)

Double-click IronPet.cmd. It starts the desktop app, ironpet.exe. The app starts IronPetHost.exe in the background (its output goes
to %LOCALAPPDATA%\IronPet\host.log) and pairs with it on the first start. If the host stops, the app starts it again. Windows SmartScreen warns about
an unsigned download: choose "More info", then "Run anyway".

Your data lives in %LOCALAPPDATA%\IronPet. Quit in the tray menu closes the app and leaves the host running, so agents and automations go on. To stop everything, choose "Quit and stop the server".

Updates: the app downloads a newer signed release in the background and shows "Restart to update" in Settings, General, Updates. The button replaces the files in this folder and opens the new version with your data and settings. The data is not in this folder. If the folder is not one you can write to (for example C:\Program Files), the app says so and links the download page. The files of an update are unpacked in .update-new and the old ones kept in .update-old until the new version has started, so do not delete those folders while an update runs. Files you add to this folder are left alone.
