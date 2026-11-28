Option Explicit
Dim fso, scriptDir, psScript, shell, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
psScript = fso.BuildPath(scriptDir, "usb-proxy-auto.ps1")
cmd = "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & psScript & """ -Mode Watch"
Set shell = CreateObject("WScript.Shell")
shell.Run cmd, 0, True
