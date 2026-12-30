# Checks the key sequences and the crash rules. Needs no monitor and sends nothing.
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '..\windows-nvidia'
Add-Type -Path (Join-Path $source 'HotkeySequence.cs')
Add-Type -Path (Join-Path $source 'Watchdog.cs')
$script:failed = 0
function Confirm-Result($name, $actual, $expected) {
    if ($actual -ceq $expected) { "ok    $name" } else { $script:failed++; "FAIL  $name`: got [$actual], expected [$expected]" }
}

# Keys: S = Scroll Lock, E = Enter, "u" = released, then the time in ms. Result: action, then the hidden keys.
$codes = @{ S = 0x91; E = 0x0D; K = 0x4B; U = 0x55; P = 0x50; A = 0x41 }
function Test-Keys($name, $keys, $expected) {
    $sequence = New-Object HotkeySequence; $fired = @(); $hidden = ''
    foreach ($entry in $keys -split ' ') {
        $key, $time = $entry -split '@'
        if ($sequence.Key($codes[$key.Substring(0, 1)], -not $key.EndsWith('u'), [long]$time)) { $hidden += $key }
        if ($sequence.Fired -ne 'None') { $fired += [string]$sequence.Fired }
    }
    Confirm-Result $name "$($fired -join ',') $hidden" $expected
}
$twice = 'S@0 Su@50 S@200 Su@250'
Test-Keys 'Enter switches' "$twice E@600 Eu@650" 'Switch EEu'
Test-Keys 'P splits' "$twice P@500 Pu@550 E@800 Eu@850" 'Split PPuEEu'
Test-Keys 'K moves mouse and keyboard' "$twice K@500 Ku@550 E@800 Eu@850" 'Input KKuEEu'
Test-Keys 'U moves USB' "$twice U@500 Uu@550 E@800 Eu@850" 'UsbOnly UUuEEu'
Test-Keys 'P held down' "$twice P@500 P@530 E@800 Eu@850 Pu@900" 'Split PPEEuPu'
Test-Keys 'other key in between' "$twice A@300 Au@350 E@600 Eu@650" ' '
Test-Keys 'P too late' "$twice P@2500 Pu@2550 E@2700 Eu@2750" ' '
Test-Keys 'Scroll Lock only once' 'S@0 Su@50 P@200 Pu@250 E@400 Eu@450' ' '
Test-Keys 'Scroll Lock too slow' 'S@0 Su@50 S@900 Su@950 E@1000 Eu@1050' ' '
Test-Keys 'normal typing' 'P@0 Pu@50 K@100 Ku@150 E@200 Eu@250' ' '

# Crash rules: one tick per second. The script returns contact, goodbye, USB here; $null means this computer slept.
# Result: the seconds at which USB is fetched.
function Test-Crash($name, $seconds, $script, $expected) {
    $watchdog = New-Object Watchdog; $fetched = @()
    foreach ($t in 0..$seconds) {
        $state = & $script $t
        if ($null -ne $state -and $watchdog.Tick([long]$t * 1000, [bool]$state[0], [bool]$state[1], [bool]$state[2])) { $fetched += $t }
    }
    Confirm-Result $name ($fetched -join ',') $expected
}
function Test-Beat($t) { $t % 3 -eq 0 }
Test-Crash 'healthy' 200 { param($t) , @((Test-Beat $t), $false, $false) } ''
Test-Crash 'crash while in use' 200 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, ($t -lt 20)) } '90'
Test-Crash 'never heard of it' 200 { param($t) , @($false, $false, ($t -lt 100)) } ''
Test-Crash 'second visit may stay' 400 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, ($t -lt 100 -or ($t -gt 130 -and $t -lt 200))) } '130'
Test-Crash 'restart is no crash' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 61), ($t -lt 20)) } ''
Test-Crash 'goodbye with the last beat' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 60), ($t -lt 20)) } ''
Test-Crash 'visit after a goodbye' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), ($t -eq 61), ($t -lt 150)) } ''
Test-Crash 'back again, then crash' 400 { param($t) , @((($t -le 60 -or ($t -ge 120 -and $t -le 180)) -and (Test-Beat $t)), ($t -eq 61), ($t -lt 20)) } '210'
Test-Crash 'network gone for 25 s' 200 { param($t) , @((($t -le 60 -or $t -ge 85) -and (Test-Beat $t)), $false, ($t -lt 20)) } ''
Test-Crash 'USB is here anyway' 300 { param($t) , @(($t -le 60 -and (Test-Beat $t)), $false, $true) } ''
Test-Crash 'this computer slept' 200 { param($t) if ($t -gt 60 -and $t -lt 150) { $null } else { , @(($t -le 60 -and (Test-Beat $t)), $false, $false) } } ''

if ($script:failed) { "$($script:failed) failed"; exit 1 }
'All passed'
