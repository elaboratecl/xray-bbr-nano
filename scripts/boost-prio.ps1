foreach ($name in @('vmmemWSL', 'wslrelay', 'xray', 'v2rayN')) {
    Get-Process -Name $name -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.PriorityClass = 'AboveNormal' } catch {}
    }
}
