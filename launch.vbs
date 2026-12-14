' Launch ToolsPanel without showing a console window.
Option Explicit
Dim fso, sh, basePath, ps1
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
basePath = fso.GetParentFolderName(WScript.ScriptFullName)
ps1 = basePath & "\panel.ps1"
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps1 & """", 0, False