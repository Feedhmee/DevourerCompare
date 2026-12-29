DEVOURER COMPARE

INSTALL
1. Copy the DevourerCompare folder into:
   World of Warcraft\_retail_\Interface\AddOns
2. Log in at https://www.warcraftlogs.com/api/clients and click Create Client.
   Name: anything. Redirect URL: http://localhost
   Leave "Public Client" unticked if you see it.
3. Open DevourerCompare\Updater and double-click Update.bat.
   Paste the Client ID and Client Secret. You only do this once.
4. Start WoW (or type /reload) and type /dvc

UPDATE LATER
Run Update.bat again, then type /reload. Logs it already has are not downloaded again.

AUTOMATIC UPDATE (optional)
Double-click Updater\AutoUpdate.bat and choose a time. Windows then downloads new
logs once a day in the background. Run the same file again to turn it off, and do
that before you uninstall the addon. The last result is in
%LOCALAPPDATA%\DevourerCompare\auto.log

NOTES
- The first run can take a while. Warcraft Logs has an hourly limit; if it is
  reached the updater waits and then continues.
- Your secret is encrypted by Windows in %LOCALAPPDATA%\DevourerCompare.
  It is never written into the addon folder.
- Rankings list only each player's best kill. If someone's best kill is older
  than 14 days, their newer, lower kills are not included.
- Settings are in %LOCALAPPDATA%\DevourerCompare\config.json (created on the
  first run). Logs are in the DevourerCompare_Data addon. Updates keep both. To download only some bosses:
  "OnlyBosses": ["Nek'zali the Soulcoiler", "The Coiled Altar"]
- Every boss first gets 25 logs, then the rest up to 100. The order is Mythic,
  Mythic+, Heroic. To leave something out, change this line in config.json:
  "Difficulties": ["Mythic", "Mythic+", "Heroic"]  and add  "SettingsVersion": 2
- The Void Meta page (under More pages) compares your 3 newest raid kills per boss.
  It appears once all logs of that boss are downloaded.
- Mythic+ compares your runs with 30 top logs of the same key level.
- After a big patch, WoW may call the addon out of date. Tick
  "Load out of date AddOns" in the AddOns list.
