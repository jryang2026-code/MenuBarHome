# Presses Yes on the app's own "allow this address" message box, like a user would, and logs its text.
param([string]$Log)
Add-Type @'
using System; using System.Text; using System.Runtime.InteropServices;
public static class Dlg {
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindowW(string c, string t);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h, int id);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
}
'@
$deadline = (Get-Date).AddMinutes(10)
while ((Get-Date) -lt $deadline) {
  $h = [Dlg]::FindWindowW('#32770', 'MenuBarHome')
  if ($h -ne [IntPtr]::Zero) {
    $sb = New-Object System.Text.StringBuilder 1024
    [void][Dlg]::GetWindowTextW([Dlg]::GetDlgItem($h, 0xFFFF), $sb, 1024)
    Add-Content -Path $Log -Encoding utf8 -Value $sb.ToString()
    [void][Dlg]::PostMessageW($h, 0x0111, [IntPtr]6, [IntPtr]::Zero)
    Start-Sleep -Seconds 1
  }
  Start-Sleep -Milliseconds 300
}
