// Windowless launcher for the scheduled update task.
//
//   wscript.exe //B //Nologo //E:JScript run-hidden.js <script.ps1> [arguments]
//
// "powershell.exe -WindowStyle Hidden" still creates a console window first and hides
// it afterwards. Under a task that runs with highest privileges that window takes the
// foreground from whatever the logged-on user is doing; a normal-privilege program
// (the ERP automation) then cannot move the mouse until the task ends.
// wscript.exe has no console of its own, and Run(..., 0, true) starts PowerShell with
// its console hidden from the first moment, waits for it and returns its exit code.
//
// //B is required on the task's command line: without it a script error shows a
// message box that nobody is there to close.
// JScript on purpose, not VBScript: Windows is retiring VBScript.
// The task's action is set by ensure-task-settings.ps1. ASCII only.
var args = WScript.Arguments;
if (args.length < 1) {
    WScript.Quit(2);
}
var command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + args(0) + '"';
for (var i = 1; i < args.length; i++) {
    command += ' "' + args(i) + '"';
}
WScript.Quit(new ActiveXObject("WScript.Shell").Run(command, 0, true));
