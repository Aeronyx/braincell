# Braincell Wrapped on Windows: fetches wrapped.py and runs it. See the top of wrapped.py for what it counts.
# It uses your Python if you have one. If not, it borrows a portable copy from python.org and deletes it afterwards.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072    # TLS 1.2
    $dir = Join-Path $env:TEMP ('braincell-wrapped-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir | Out-Null
    try {
        $script = Join-Path $dir 'wrapped.py'
        Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/Aeronyx/braincell/wrapped/wrapped.py' -OutFile $script

        $python = $null
        foreach ($name in 'py', 'python', 'python3') {
            try {
                $found = "$(& $name -I -c 'import sys; print(sys.executable if sys.version_info[:2] > (3, 7) else 0)' 2>$null)".Trim()
                if ($found -match '\.exe$') { $python = $found; break }
            } catch { }
        }
        if (-not $python) {
            Write-Host 'Fetching a portable Python from python.org (about 11 MB, deleted when this is done)...'
            $kind = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
            $zip = Join-Path $dir 'python.zip'
            Invoke-WebRequest -UseBasicParsing "https://www.python.org/ftp/python/3.13.9/python-3.13.9-embed-$kind.zip" -OutFile $zip
            Expand-Archive -Path $zip -DestinationPath (Join-Path $dir 'python')
            $python = Join-Path $dir 'python\python.exe'
        }
        # Start-Process keeps the keyboard and screen connected, so the questions work
        Start-Process -FilePath $python -ArgumentList '-I', ('"' + $script + '"') -NoNewWindow -Wait
    } finally {
        Remove-Item -Recurse -Force -Path $dir -ErrorAction SilentlyContinue
    }
}
