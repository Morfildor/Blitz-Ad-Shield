' Starts the tray controller without a console window.
Option Explicit
Dim shell, fso, folder, q, script, pending, command
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
folder = fso.GetParentFolderName(WScript.ScriptFullName)
q = Chr(34)
' A downloaded update is installed by the bootstrap script before the tray opens.
' With nothing to install, open the tray directly: one PowerShell start-up less.
pending = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%") & "\BlitzAdShield\Updater\pending.json"
script = folder & "\Blitz-Ad-Shield-Tray.ps1"
If fso.FileExists(pending) Or Not fso.FileExists(script) Then script = folder & "\Start-Blitz-Ad-Shield.ps1"
command = "powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File " & q & script & q
shell.Run command, 0, False
