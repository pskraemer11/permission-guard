# Startet den lokalen Entscheider fuer Ebene 1 und 3 (permission-guard/reviewer.js).
#
#   .\scripts\start-reviewer.ps1                    # Kev-4B (Entscheidungsmodell) auf Port 8080
#   .\scripts\start-reviewer.ps1 -Port 8081         # anderer Port
#   .\scripts\start-reviewer.ps1 -ModelPath <pfad>  # anderes GGUF
#   .\scripts\start-reviewer.ps1 -Np 1              # ein Slot (kein Prefix-Teilen)
#   .\scripts\start-reviewer.ps1 -Cpu -Server <cpu-llama-server>  # ohne GPU-Offload
#   .\scripts\start-reviewer.ps1 -Stop              # beendet den Prozess auf diesem Port
#
#   Der Pfad zu llama-server.exe kommt aus -Server, sonst aus
#   $env:LLAMA_CPP_SERVER_EXE, sonst aus dem PATH, sonst aus dem eingebauten
#   Standardpfad (RTX-Build). Eine gesetzte, aber nicht vorhandene Variable wird
#   uebersprungen.
#
# Der Reviewer ist optional: laeuft er nicht, bleibt jede nicht einordenbare
# Anfrage bei "ask" (fail closed). Gestartet wird er vom Plugin (ensureRunning
# in reviewer.js) beim Oeffnen von OpenCode und vom Watchdog, wenn er fehlt;
# beendet wird er vom Watchdog, sobald kein OpenCode mehr laeuft. Dieser Aufruf
# bleibt der Weg von Hand.

param(
  [int]$Port = 8080,
  [string]$ModelPath = "D:\LLM-Modelle\Llama-GGUF\ggml-org\Kev-4B-GGUF\Kev-4B-Q4_K_M.gguf",
  [string]$Server = "",
  [string]$DraftPath = "",
  # Stapelgroesse fuer den Prompt. WICHTIG: Entscheidungsmodelle laufen im
  # Embedding-Modus; dort erzwingt llama.cpp: n_batch = n_ubatch, und Frage samt
  # Antwortoptionen muss in EINEN Stapel passen. 2048 deckt gemessen 48000
  # Zeichen (21.11.2026, Kev-4B) und halbiert den Compute-Puffer gegenueber
  # 4096 (2149 statt 4297 MiB). Die Werte hier uebersteuern die
  # chat-taugliche Einstellung in %APPDATA%\llama.cpp\config.ini.
  [int]$Batch = 2048,
  [int]$Ubatch = 2048,
  # Slots. Ein Decision-Request mit mehreren Fragen erzeugt einen Task je Frage;
  # der gemeinsame Prefix wird nur zwischen Slots wiederverwendet. Vorgabe 5,
  # weil der Reviewer fuenf Fragen stellt: gemessen 20.11.2026 Kev-4B 236 ms
  # mit einem Slot gegen 159 ms mit fuenf. Bei -np 1 teilt sich nichts.
  [int]$Np = 5,
  # Unified KV: ein gemeinsamer KV-Puffer fuer alle Slots, -c bleibt dann ein
  # Pool statt 16384 bzw. 32768/Np je Slot.
  # Die Vorgabe von llama-server greift nur, wenn die Slotzahl "auto" ist;
  # bei ausdruecklichem -np ist Unified aus. Deshalb setzt das Skript es
  # bei mehr als einem Slot selbst (llama-server --help, gemessen).
  [switch]$KvUnified,
  [switch]$Cpu,
  [switch]$Stop
)

$pidFile = Join-Path $env:TEMP "permission-guard-reviewer-$Port.pid"

if ($Stop) {
  # Erste Wahl: PID aus der Startdatei. Get-NetTCPConnection und netstat sind
  # hier unzuverlaessig (Bindung je nach Backend, lokalisierte Zustaende).
  $pidFile = Join-Path $env:TEMP "permission-guard-reviewer-$Port.pid"
  if (Test-Path -LiteralPath $pidFile) {
    $procId = Get-Content -LiteralPath $pidFile | Select-Object -First 1
    if ($procId -and (Get-Process -Id $procId -ErrorAction SilentlyContinue)) {
      Stop-Process -Id $procId -Force
      Remove-Item -LiteralPath $pidFile -Force
      "gestoppt (Port $Port, PID $procId)"
      exit 0
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
  }
  $pids = @()
  try {
    $pids = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
      Select-Object -ExpandProperty OwningProcess -Unique
  } catch { }
  if (-not $pids -or $pids.Count -eq 0) {
    foreach ($line in (netstat -ano)) {
      if ($line -match '(?i)LISTENING|ABHÖREN' -and $line -match ":$Port\s") {
        $parts = ($line -split '\s+') | Where-Object { $_ }
        if ($parts.Count -ge 5) { $pids += [int]$parts[-1] }
      }
    }
    $pids = $pids | Select-Object -Unique
  }
  if (-not $pids -or $pids.Count -eq 0) { "kein Prozess auf Port $Port"; exit 0 }
  $pids | ForEach-Object { Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue }
  "gestoppt (Port $Port)"
  exit 0
}

# Pfad zu llama-server.exe: -Server, sonst $env:LLAMA_CPP_SERVER_EXE, sonst
# PATH, sonst der eingebaute Standardpfad (RTX-Build). Eine gesetzte, aber
# fehlende Variable wird uebersprungen - ein veralteter Prozesswert soll den
# Start nicht blockieren; ohne Treffer bleibt $Server leer.
if (-not $Server) {
  foreach ($kandidat in @(
      $env:LLAMA_CPP_SERVER_EXE,
      (Get-Command llama-server -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source),
      "C:\Program Files\Llama.cpp-rtx5060ti\bin\llama-server.exe")) {
    if ($kandidat -and (Test-Path -LiteralPath $kandidat)) { $Server = $kandidat; break }
  }
}
if (-not $Server) {
  "llama-server.exe nicht gefunden: -Server setzen oder LLAMA_CPP_SERVER_EXE pflegen."
  exit 1
}
if (-not (Test-Path -LiteralPath $Server)) { "llama-server nicht gefunden: $Server"; exit 1 }
if (-not (Test-Path -LiteralPath $ModelPath)) { "Modell nicht gefunden: $ModelPath"; exit 1 }

$alive = $false
try {
  $h = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 5 -ErrorAction Stop
  $alive = $h.StatusCode -eq 200
} catch { }
if ($alive) { "Port $Port ist bereits belegt - laeuft der Reviewer schon?"; exit 0 }

$log = Join-Path $env:TEMP "permission-guard-reviewer-$Port.log"

# Gesamtbudget fuer Start und Bereitschaft. Ein haengender Start kostete am
# 21.11.2026 zweimal 10 bis 15 Minuten: Der Server war laenger bereit, das
# Skript merkte es nicht und blockierte beim Oeffnen der Log-Datei.
$startBudgetSeconds = 120
$deadline = (Get-Date).AddSeconds($startBudgetSeconds)

# Laeuft unser Server bereits, aber laedt noch, dann warten statt einen
# zweiten zu starten. Am 21.11.2026 starteten zwei Aufrufer im Abstand von
# 10 s je einen Server; beide luden 3,6 GB, einer bekam keinen Port und
# belegte den Grafikspeicher umsonst.
# Erkannt wird der eigene Server an Modellpfad und Port in der Kommandozeile;
# ein fremder llama-server auf anderem Port wird nicht als "unserer" gezaehlt.
$eigene = @(
  Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($ModelPath) -and $_.CommandLine.Contains("--port $Port") }
)
if ($eigene.Count -gt 0) {
  $ids = ($eigene | Select-Object -ExpandProperty ProcessId) -join ', '
  "llama-server laeuft bereits (PID $ids) - warte auf geladenes Modell"
  $letzterFehler = "keine Antwort"
  while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    try {
      $h = Invoke-WebRequest -Uri "http://[IP_ADDRESS]:$Port/health" -TimeoutSec 5 -ErrorAction Stop
      if ($h.StatusCode -eq 200) {
        $model = "unbekannt"
        try {
          $models = Invoke-RestMethod -Uri "http://[IP_ADDRESS]:$Port/v1/models" -TimeoutSec 5 -ErrorAction Stop
          $loaded = @($models.data)[0].id
          if ($loaded) { $model = $loaded }
        } catch { }
        "Reviewer bereit: http://[IP_ADDRESS]:$Port/v1 (bereits gestartet, Modell: $model)"
        exit 0
      }
    } catch {
      $letzterFehler = $_.Exception.Message
    }
  }
  "llama-server laeuft (PID $ids), meldet aber nach $startBudgetSeconds s kein geladenes Modell"
  "Letzter Fehler: $letzterFehler"
  "Nicht doppelt starten. Pruefen mit: scripts/start-reviewer.ps1 -Stop, dann neu starten."
  exit 1
}

function Test-FileWritable {
  param([string]$Path)
  try {
    $stream = [System.IO.File]::Open(
      $Path,
      [System.IO.FileMode]::Append,
      [System.IO.FileAccess]::Write,
      [System.IO.FileShare]::None)
    $stream.Close()
    return $true
  } catch {
    return $false
  }
}

# Der Vorgaenger haelt die Log-Datei noch, dann blockiert Start-Process ohne
# Meldung. Erst warten, bis beide Dateien frei sind, sonst klar abbrechen.
$logFree = $false
for ($i = 0; $i -lt 40; $i++) {
  if ((Test-FileWritable $log) -and (Test-FileWritable "$log.err")) { $logFree = $true; break }
  Start-Sleep -Milliseconds 250
}
if (-not $logFree) {
  # Ausweichen statt abbrechen: Ein Server ohne Standard-Log ist besser als
  # keiner. Der Abbruch kostete am 21.11.2026 den ganzen Kaltstart; der
  # Aufwaermlauf lief 90 s ins Leere, der Watchdog startete erst Minuten spaeter.
  $fallback = "$log.$PID"
  if ((Test-FileWritable $fallback) -and (Test-FileWritable "$fallback.err")) {
    $log = $fallback
    "Log-Datei belegt, Ausweichdatei: $log"
  }
  else {
    "Log-Datei wird noch gehalten: $log.err"
    "Vorgaenger beenden (scripts/start-reviewer.ps1 -Stop) oder kurz warten."
    exit 1
  }
}

# Standard bleibt CUDA/GPU. -Cpu ist fuer einen separaten CPU-Build ohne CUDA
# gedacht. --no-op-offload gehoert nicht dazu: Er bremst auch den reinen
# CPU-Build (Smoke 17.11.2026, zwei Aufrufe ueber 6000 ms).
# -cram, --cache-ram N 	set the maximum cache size in MiB (default: 8192, 0 for decision models ...)
$gpuLayers = $Cpu ? '0' : 'all'
$serverArgs = @('-m', $ModelPath, '-c', '16384', '-np', "$Np", '-b', "$Batch", '-ub', "$Ubatch", '-cram', '0', '--port', "$Port", '--no-webui', '-ngl', $gpuLayers, '--jinja')
if ($KvUnified -or $Np -gt 1) { $serverArgs += @('--kv-unified') }
if ($DraftPath) { $serverArgs += @('--model-draft', $DraftPath) }
# Start. Die Log-Dateien sind oben geprueft; damit blockiert Start-Process
# nicht am Vorgaenger. Die Zeit vor und nach dem Aufruf wird gemessen, weil
# genau dieser Aufruf am 21.11.2026 zweimal haengen blieb.
$started = Get-Date
$proc = Start-Process -FilePath $Server -WindowStyle Hidden -ArgumentList $serverArgs `
  -PassThru -RedirectStandardOutput $log -RedirectStandardError "$log.err"
$proc.Id | Set-Content -LiteralPath $pidFile
$startSeconds = [int]((Get-Date) - $started).TotalSeconds
if ($startSeconds -gt 10) { "Hinweis: Start-Process brauchte $startSeconds s - Log-Datei war blockiert?" }

while ((Get-Date) -lt $deadline) {
  Start-Sleep -Milliseconds 500
  try {
    $h = Invoke-WebRequest -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 5 -ErrorAction Stop
    if ($h.StatusCode -eq 200) { "Reviewer bereit: http://127.0.0.1:$Port/v1 (Log: $log)"; exit 0 }
  } catch { }
}
"Reviewer nicht bereit nach $startBudgetSeconds s - Log: $log.err"
"Prozess PID $($proc.Id) laeuft weiter; beenden mit scripts/start-reviewer.ps1 -Stop."
exit 1
