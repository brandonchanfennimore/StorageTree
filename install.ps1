# Installs or updates StorageTree for the current user, without questions. No administrator rights needed.
#   irm https://raw.githubusercontent.com/brandonchanfennimore/StorageTree/main/install.ps1 | iex
& {
    $ErrorActionPreference = 'Stop'
    $url = if ($env:STORAGETREE_URL) { $env:STORAGETREE_URL } else { 'https://github.com/brandonchanfennimore/StorageTree/releases/latest/download/StorageTree-Setup.exe' }
    if (Get-Process StorageTree -ErrorAction SilentlyContinue) { throw 'StorageTree is running. Close it, then try again.' }

    Write-Host 'Downloading StorageTree...'
    $setup = "$env:TEMP\StorageTree-Setup.exe"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    (New-Object Net.WebClient).DownloadFile($url, $setup)
    $open = if ($env:STORAGETREE_NO_OPEN) { 0 } else { 1 }
    $p = Start-Process $setup "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /OPEN=$open" -PassThru
    $null = $p.Handle  # without this, the exit code is lost
    $p.WaitForExit()   # not -Wait, which would also wait for StorageTree itself to close
    Remove-Item $setup -ErrorAction SilentlyContinue
    if ($p.ExitCode) { throw "The setup failed (code $($p.ExitCode)). StorageTree needs 64-bit Windows 10 version 1903 or later." }
    Write-Host 'Installed. You can also open StorageTree from the Start menu.'
}
