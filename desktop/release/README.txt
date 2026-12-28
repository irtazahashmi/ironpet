ironpet for Windows (unsigned)

Double-click IronPet.cmd. It starts the desktop app, ironpet.exe. The app starts IronPetHost.exe in the background (its output goes
to %LOCALAPPDATA%\IronPet\host.log) and pairs with it on the first start. If the host stops, the app starts it again. Windows SmartScreen warns about
an unsigned download: choose "More info", then "Run anyway".

Your data lives in %LOCALAPPDATA%\IronPet. Quit in the tray menu closes the app and leaves the host running, so agents and automations go on. To stop everything, choose "Quit and stop the server".
