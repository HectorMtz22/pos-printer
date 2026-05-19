#requires -Version 5.1
<#
.SYNOPSIS
  setup_pos_pdf_printer.ps1 — Windows port of the macOS POS PDF printer.

.DESCRIPTION
  Crea una impresora virtual en Windows para PROBAR EL LAYOUT de tickets
  POS (Kiwi POS) generados como ESC/POS desde Flutter.

  Arquitectura:

    Flutter / nc / lpr  --TCP-->  127.0.0.1:9101
                                       |
                                       v
                            posprinterd.py  (ScheduledTask AtLogOn)
                                       |
                                       v
                            escpos_to_pdf.py
                                       |
                                       v
                            %USERPROFILE%\pos_tickets_pdf\ticket_*.pdf

  Equivalente del macOS setup_pos_pdf_printer.sh — escucha en
  127.0.0.1:9101 (mismo puerto que macOS) y convierte ESC/POS a PDF
  con reportlab. Tambien crea una impresora "POS_PDF" en Settings →
  Bluetooth & devices → Printers & scanners apuntando a un Standard
  TCP/IP port local; en su mayoria sirve como sanity check. Desde
  Flutter el camino recomendado sigue siendo TCP directo a
  127.0.0.1:9101.

.PARAMETER Action
  install   crea venv, daemon, scheduled task e impresora de Windows.
  selftest  envia un ticket de prueba a 127.0.0.1:9100 y abre el PDF.
  status    muestra estado de daemon, impresora, puerto y PDFs.
  remove    elimina scheduled task e impresora (conserva venv y PDFs).

.NOTES
  Requiere Python 3.9+ en PATH (o `py` launcher). El install necesita
  administrador (para crear la impresora y el TCP port); el daemon
  corre como el usuario actual.

  Salida:  %USERPROFILE%\pos_tickets_pdf\
  Instal:  %LOCALAPPDATA%\pos_pdf_filter\
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [string]$Action
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---- Config --------------------------------------------------------------
# Port 9101 mirrors the macOS sibling so the same Flutter network-printer
# config works on both platforms; 9100 collides with real JetDirect setups
# more often than 9101 does, which is why mac chose 9101.
$Script:Port      = 9101
$Script:Queue     = 'POS_PDF'
$Script:PortName  = 'POS_PDF_PORT'
$Script:TaskName  = 'POS_PDF_Daemon'
$Script:OutDir    = Join-Path $env:USERPROFILE 'pos_tickets_pdf'
$Script:FilterDir = Join-Path $env:LOCALAPPDATA 'pos_pdf_filter'
$Script:FilterPy  = Join-Path $Script:FilterDir 'escpos_to_pdf.py'
$Script:DaemonPy  = Join-Path $Script:FilterDir 'posprinterd.py'
$Script:DaemonLog = Join-Path $Script:FilterDir 'posprinterd.log'
$Script:VenvDir   = Join-Path $Script:FilterDir '.venv'
$Script:VenvPy    = Join-Path $Script:VenvDir 'Scripts\python.exe'
$Script:VenvPyw   = Join-Path $Script:VenvDir 'Scripts\pythonw.exe'
# Orphan from older installs that used a .cmd wrapper; deleted at install.
$Script:LegacyWrapper = Join-Path $Script:FilterDir 'posprinterd_run.cmd'

# ---- Output helpers ------------------------------------------------------
function Write-Heading([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Write-Err([string]$m)     { Write-Host "    $m" -ForegroundColor Red }

# ---- Privilege check -----------------------------------------------------
function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $p  = [Security.Principal.WindowsPrincipal]::new($id)
  return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---- Python detection ----------------------------------------------------
function Resolve-Python {
  $candidates = @(
    @{ Cmd = 'py';     Pre = @('-3') }
    @{ Cmd = 'python'; Pre = @()     }
  )
  foreach ($c in $candidates) {
    $cmd = Get-Command $c.Cmd -ErrorAction SilentlyContinue
    if (-not $cmd) { continue }
    try {
      $verArgs = $c.Pre + @('--version')
      $v = & $c.Cmd @verArgs 2>&1
      if ($LASTEXITCODE -eq 0 -and "$v" -match 'Python\s+3\.(\d+)') {
        $minor = [int]$Matches[1]
        if ($minor -ge 9) {
          return [pscustomobject]@{
            Exe        = $cmd.Source
            LaunchArgs = $c.Pre
            Version    = "$v".Trim()
          }
        }
      }
    } catch { continue }
  }
  return $null
}

# ---- Embedded filter (ESC/POS → PDF) ------------------------------------
function Write-FilterPy {
  New-Item -ItemType Directory -Force -Path $Script:FilterDir | Out-Null
  $code = @'
#!/usr/bin/env python3
"""
Convierte un flujo ESC/POS (stdin) a un PDF tipo ticket termico.

Identico al filtro de macOS, con dos adaptaciones para Windows:
  - usa POS_PDF_OUT_DIR si esta definido (lo setea el wrapper);
  - en Windows abre el PDF con os.startfile() en lugar de `open`.
"""
import sys
import os
import argparse
import datetime

ESC, GS, LF, CR, HT, FF = 0x1B, 0x1D, 0x0A, 0x0D, 0x09, 0x0C
OUT_DIR = os.environ.get("POS_PDF_OUT_DIR") \
    or os.path.join(os.path.expanduser("~"), "pos_tickets_pdf")


class Line:
    __slots__ = ("text", "align", "bold", "dw", "dh", "ul")

    def __init__(self):
        self.text = ""
        self.align = "left"
        self.bold = self.dw = self.dh = self.ul = False


class Parser:
    """Parser ESC/POS tolerante: ignora lo que no reconoce."""

    def __init__(self):
        self.lines, self.cur = [], Line()
        self.align = "left"
        self.bold = self.ul = self.dw = self.dh = False

    def _flush(self):
        c = self.cur
        c.align, c.bold, c.ul, c.dw, c.dh = (
            self.align, self.bold, self.ul, self.dw, self.dh)
        self.lines.append(c)
        self.cur = Line()

    def feed(self, data):
        i, n = 0, len(data)
        while i < n:
            b = data[i]
            if b == ESC:
                i = self._esc(data, i); continue
            if b == GS:
                i = self._gs(data, i); continue
            if b == LF:
                self._flush(); i += 1; continue
            if b == CR:
                i += 1; continue
            if b == HT:
                self.cur.text += "    "; i += 1; continue
            if b == FF:
                i += 1; continue
            try:
                ch = bytes([b]).decode("cp437")
            except Exception:
                ch = "?"
            if b >= 32:
                self.cur.text += ch
            i += 1
        if self.cur.text:
            self._flush()

    def _esc(self, d, i):
        if i + 1 >= len(d):
            return i + 1
        c = d[i + 1]
        if c == 0x40:
            self.align = "left"
            self.bold = self.ul = self.dw = self.dh = False
            return i + 2
        if c == 0x61 and i + 2 < len(d):
            self.align = {0: "left", 1: "center", 2: "right"}.get(
                d[i + 2], "left")
            return i + 3
        if c == 0x45 and i + 2 < len(d):
            self.bold = d[i + 2] != 0
            return i + 3
        if c == 0x2D and i + 2 < len(d):
            self.ul = d[i + 2] != 0
            return i + 3
        if c == 0x21 and i + 2 < len(d):
            n = d[i + 2]
            self.bold = bool(n & 0x08)
            self.dh = bool(n & 0x10)
            self.dw = bool(n & 0x20)
            self.ul = bool(n & 0x80)
            return i + 3
        if c == 0x64 and i + 2 < len(d):
            for _ in range(d[i + 2]):
                self._flush()
            return i + 3
        return i + 2

    def _gs(self, d, i):
        if i + 1 >= len(d):
            return i + 1
        c = d[i + 1]
        if c == 0x56:
            self._flush()
            cut = Line()
            cut.text = "- - - - - - - - - - - - - - - - - - - - - - - -"
            self.lines.append(cut)
            return (i + 4 if (i + 3 < len(d) and d[i + 2] in (65, 66))
                    else i + 3)
        if c == 0x21 and i + 2 < len(d):
            n = d[i + 2]
            self.dw = bool((n >> 4) & 0xF)
            self.dh = bool(n & 0xF)
            return i + 3
        return i + 2


def build_pdf(lines, path, paper_mm=80):
    from reportlab.pdfgen import canvas
    from reportlab.pdfbase.pdfmetrics import stringWidth

    MM = 2.834645669
    PAGE_W = paper_mm * MM
    MARGIN = 5 * MM
    usable = PAGE_W - 2 * MARGIN

    cols = 48 if paper_mm >= 80 else 32
    size = 12.0
    while size > 4:
        if stringWidth("X" * cols, "Courier", size) <= usable:
            break
        size -= 0.25
    base = size
    line_gap = base * 1.45

    total_h = MARGIN
    for ln in lines:
        total_h += line_gap * (1.9 if ln.dh else 1.0)
    total_h += MARGIN
    PAGE_H = max(120, total_h)

    c = canvas.Canvas(path, pagesize=(PAGE_W, PAGE_H))
    y = PAGE_H - MARGIN - base

    for ln in lines:
        sz = base * (1.7 if ln.dh else 1.0)
        font = "Courier-Bold" if ln.bold else "Courier"
        txt = ln.text if ln.text else " "

        scale_x = 1.9 if ln.dw else 1.0
        tw = stringWidth(txt, font, sz) * scale_x

        if ln.align == "center":
            x = max(MARGIN, (PAGE_W - tw) / 2)
        elif ln.align == "right":
            x = max(MARGIN, PAGE_W - tw - MARGIN)
        else:
            x = MARGIN

        c.saveState()
        c.setFont(font, sz)
        if scale_x != 1.0:
            c.translate(x, y)
            c.scale(scale_x, 1.0)
            c.drawString(0, 0, txt)
        else:
            c.drawString(x, y, txt)
        c.restoreState()

        if ln.ul:
            c.setLineWidth(0.6)
            c.line(x, y - 2, x + tw, y - 2)

        y -= line_gap * (1.9 if ln.dh else 1.0)

    c.showPage()
    c.save()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mm", type=int, default=80, choices=[58, 80])
    args, _ = ap.parse_known_args()

    os.makedirs(OUT_DIR, exist_ok=True)
    data = sys.stdin.buffer.read()
    p = Parser()
    p.feed(data)
    # Microsecond suffix evita colisiones cuando llegan varios jobs
    # en el mismo segundo (Flutter encadena impresiones rapidas).
    ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S_%f")
    path = os.path.join(OUT_DIR, "ticket_%s.pdf" % ts)
    build_pdf(p.lines, path, args.mm)
    try:
        if sys.platform == "win32":
            os.startfile(path)  # type: ignore[attr-defined]
        else:
            os.system('open "%s" >/dev/null 2>&1' % path)
    except Exception:
        pass
    sys.stderr.write("[escpos_to_pdf] PDF generado: %s\n" % path)


if __name__ == "__main__":
    main()
'@
  Set-Content -Path $Script:FilterPy -Value $code -Encoding UTF8
}

# ---- Embedded daemon (TCP server on 127.0.0.1:Port) ---------------------
function Write-DaemonPy {
  New-Item -ItemType Directory -Force -Path $Script:FilterDir | Out-Null
  $code = @'
#!/usr/bin/env python3
"""
Daemon TCP estilo JetDirect: escucha en 127.0.0.1:9101 (mismo puerto
que la version macOS), lee los bytes de cada conexion hasta EOF (o
IDLE_TIMEOUT) y los pasa por escpos_to_pdf.py.

En Windows lo lanza el ScheduledTask POS_PDF_Daemon directamente con
pythonw.exe (sin wrapper .cmd, para no flashear consola al inicio).
Si el daemon muere, Task Scheduler lo reinicia en <= 1 minuto via su
politica de restart-on-failure.

Como pythonw.exe descarta stderr/stdout, el daemon escribe su propio
log al archivo apuntado por POSPRINTERD_LOG (default:
%LOCALAPPDATA%\\pos_pdf_filter\\posprinterd.log).
"""
import argparse
import os
import socket
import subprocess
import sys
import threading

HOST = "127.0.0.1"
DEFAULT_PORT = int(os.environ.get("POSPRINTERD_PORT", "9101"))
FILTER_DIR = os.environ.get("POS_PDF_FILTER_DIR") \
    or os.path.join(os.environ.get("LOCALAPPDATA",
                                    os.path.expanduser("~")),
                    "pos_pdf_filter")
VENV_PY = os.environ.get("POS_PDF_VENV_PY") \
    or os.path.join(FILTER_DIR, ".venv", "Scripts", "python.exe")
FILTER = os.environ.get("POS_PDF_FILTER") \
    or os.path.join(FILTER_DIR, "escpos_to_pdf.py")
LOG_PATH = os.environ.get("POSPRINTERD_LOG") \
    or os.path.join(FILTER_DIR, "posprinterd.log")
IDLE_TIMEOUT = 2.0

_log_lock = threading.Lock()


def log(msg):
    line = "[posprinterd] %s\n" % msg
    try:
        with _log_lock:
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(line)
    except Exception:
        try:
            sys.stderr.write(line); sys.stderr.flush()
        except Exception:
            pass


def handle(conn, addr):
    try:
        conn.settimeout(IDLE_TIMEOUT)
        buf = bytearray()
        while True:
            try:
                chunk = conn.recv(65536)
            except socket.timeout:
                break
            if not chunk:
                break
            buf.extend(chunk)
        if not buf:
            return
        log("%s envio %d bytes" % (addr, len(buf)))
        creation = 0
        if sys.platform == "win32":
            creation = 0x08000000  # CREATE_NO_WINDOW
        try:
            subprocess.run(
                [VENV_PY, FILTER],
                input=bytes(buf),
                check=False,
                timeout=30,
                creationflags=creation,
            )
        except Exception as e:
            log("filtro fallo: %s" % e)
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    args, _ = ap.parse_known_args()
    port = args.port
    log("inicio pid=%d %s:%d filtro=%s"
        % (os.getpid(), HOST, port, FILTER))
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind((HOST, port))
    except OSError as e:
        log("bind %s:%d fallo: %s" % (HOST, port, e))
        sys.exit(1)
    s.listen(8)
    while True:
        c, a = s.accept()
        t = threading.Thread(target=handle, args=(c, a), daemon=True)
        t.start()


if __name__ == "__main__":
    main()
'@
  Set-Content -Path $Script:DaemonPy -Value $code -Encoding UTF8
}

# ---- Port helpers --------------------------------------------------------
function Test-PortListening([int]$port) {
  try {
    $c = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop
    return $null -ne $c
  } catch {
    return $false
  }
}

function Wait-ForPort([int]$port, [int]$tries = 30) {
  for ($i = 0; $i -lt $tries; $i++) {
    if (Test-PortListening $port) { return $true }
    Start-Sleep -Milliseconds 300
  }
  return $false
}

# ---- Scheduled task ------------------------------------------------------
function Unregister-DaemonTask {
  $t = Get-ScheduledTask -TaskName $Script:TaskName -ErrorAction SilentlyContinue
  if ($t) {
    try { Stop-ScheduledTask -TaskName $Script:TaskName -ErrorAction SilentlyContinue } catch {}
    Unregister-ScheduledTask -TaskName $Script:TaskName -Confirm:$false
  }
}

function Register-DaemonTask {
  # Clean up any wrapper.cmd left over from older installs (the wrapper
  # caused a console flash at logon; we now launch pythonw.exe directly).
  if (Test-Path $Script:LegacyWrapper) {
    Remove-Item $Script:LegacyWrapper -ErrorAction SilentlyContinue
  }

  $userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name

  # Launch pythonw.exe directly so no cmd.exe console flashes on logon.
  # Quote the script path in case it sits under a path with spaces.
  $actionArg = '"{0}" --port {1}' -f $Script:DaemonPy, $Script:Port
  $action = New-ScheduledTaskAction `
    -Execute $Script:VenvPyw `
    -Argument $actionArg `
    -WorkingDirectory $Script:FilterDir

  $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId

  # KeepAlive equivalent: if pythonw.exe dies, Task Scheduler re-runs
  # the action after 1 minute, up to 99 times. With the wrapper gone,
  # the action's exit code now reflects the daemon's exit code.
  $settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 99 `
    -RestartInterval (New-TimeSpan -Minutes 1) `
    -Hidden

  $principal = New-ScheduledTaskPrincipal `
    -UserId $userId `
    -LogonType Interactive `
    -RunLevel Limited

  Register-ScheduledTask `
    -TaskName $Script:TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Principal $principal `
    -Description "POS_PDF: ESC/POS virtual daemon on 127.0.0.1:$($Script:Port)" `
    -Force | Out-Null

  Start-ScheduledTask -TaskName $Script:TaskName
}

# ---- Windows printer + port ---------------------------------------------
function Remove-PosPrinter {
  if (Get-Printer -Name $Script:Queue -ErrorAction SilentlyContinue) {
    Remove-Printer -Name $Script:Queue -ErrorAction SilentlyContinue
  }
  if (Get-PrinterPort -Name $Script:PortName -ErrorAction SilentlyContinue) {
    Remove-PrinterPort -Name $Script:PortName -ErrorAction SilentlyContinue
  }
}

function Install-PosPrinter {
  if (-not (Get-PrinterDriver -Name 'Generic / Text Only' -ErrorAction SilentlyContinue)) {
    Add-PrinterDriver -Name 'Generic / Text Only'
  }

  Remove-PosPrinter

  Add-PrinterPort -Name $Script:PortName `
    -PrinterHostAddress '127.0.0.1' `
    -PortNumber $Script:Port

  Add-Printer -Name $Script:Queue `
    -DriverName 'Generic / Text Only' `
    -PortName $Script:PortName `
    -Shared:$false
}

# ---- Commands ------------------------------------------------------------
function Invoke-Install {
  if (-not (Test-Admin)) {
    Write-Err "install requires Administrator (for Windows printer + TCP port)."
    Write-Err "Open PowerShell as Administrator and run:"
    Write-Err "    $PSCommandPath install"
    exit 1
  }

  $py = Resolve-Python
  if (-not $py) {
    Write-Err "Python 3.9+ not found on PATH."
    Write-Err "Install it (recommended):"
    Write-Err "    winget install Python.Python.3.12"
    Write-Err "Then re-run: $PSCommandPath install"
    exit 1
  }
  Write-Heading "Python found: $($py.Version) at $($py.Exe)"

  Unregister-DaemonTask

  if (Test-PortListening $Script:Port) {
    Write-Err "Port $($Script:Port) is in use by another process. Free it or change \$Script:Port."
    Get-NetTCPConnection -LocalPort $Script:Port -State Listen -ErrorAction SilentlyContinue |
      Format-Table LocalAddress, LocalPort, OwningProcess
    exit 1
  }

  Write-Heading "Creating output directory: $($Script:OutDir)"
  New-Item -ItemType Directory -Force -Path $Script:OutDir   | Out-Null
  New-Item -ItemType Directory -Force -Path $Script:FilterDir | Out-Null

  Write-Heading "Preparing Python venv in $($Script:VenvDir)"
  if (-not (Test-Path $Script:VenvPy)) {
    $venvArgs = $py.LaunchArgs + @('-m', 'venv', $Script:VenvDir)
    & $py.Exe @venvArgs
    if ($LASTEXITCODE -ne 0) { throw "venv creation failed (exit $LASTEXITCODE)" }
  }

  Write-Heading "Installing reportlab into venv"
  & $Script:VenvPy -m pip install --quiet --upgrade pip
  if ($LASTEXITCODE -ne 0) { throw "pip upgrade failed (exit $LASTEXITCODE)" }
  & $Script:VenvPy -m pip install --quiet reportlab
  if ($LASTEXITCODE -ne 0) { throw "pip install reportlab failed (exit $LASTEXITCODE)" }

  Write-Heading "Writing ESC/POS → PDF filter"
  Write-FilterPy

  Write-Heading "Writing TCP daemon"
  Write-DaemonPy

  Write-Heading "Registering scheduled task $($Script:TaskName) (AtLogOn)"
  Register-DaemonTask

  Write-Heading "Waiting for daemon on 127.0.0.1:$($Script:Port)"
  if (-not (Wait-ForPort $Script:Port)) {
    Write-Err "Daemon did not open the port. Check log: $($Script:DaemonLog)"
    if (Test-Path $Script:DaemonLog) {
      Get-Content -Tail 40 $Script:DaemonLog
    }
    exit 1
  }

  Write-Heading "Creating Windows printer '$($Script:Queue)' → 127.0.0.1:$($Script:Port)"
  Install-PosPrinter

  Write-Host ""
  Write-Host "================================================================"
  Write-Host "  LISTO."
  Write-Host ""
  Write-Host "    Daemon  : 127.0.0.1:$($Script:Port)  (ScheduledTask $($Script:TaskName))"
  Write-Host "    Cola    : $($Script:Queue)           (visible en Printers & scanners)"
  Write-Host "    Salida  : $($Script:OutDir)\         (los PDFs se abren solos)"
  Write-Host "    Log     : $($Script:DaemonLog)"
  Write-Host ""
  Write-Host "  PROBAR AHORA:"
  Write-Host "    $PSCommandPath selftest"
  Write-Host ""
  Write-Host "  DESDE FLUTTER (flutter_thermal_printer / esc_pos_utils_plus):"
  Write-Host "    conecta como impresora de red a  127.0.0.1:$($Script:Port)"
  Write-Host "    (bypassea el spooler de Windows — la ruta mas fiable para ESC/POS)"
  Write-Host ""
  Write-Host "  DESDE CLI (PowerShell):"
  Write-Host "    Get-Content -Raw ticket.escpos | & '$($Script:VenvPy)' '$($Script:FilterPy)'"
  Write-Host "================================================================"
}

function Invoke-Selftest {
  if (-not (Test-PortListening $Script:Port)) {
    Write-Err "Daemon not listening on $($Script:Port). Run: $PSCommandPath install"
    exit 1
  }

  $py = Resolve-Python
  if (-not $py) {
    Write-Err "Python 3 needed to build the sample payload."
    exit 1
  }

  Write-Heading "Sending sample ticket to 127.0.0.1:$($Script:Port)"

  # Double-quoted here-string: `$ → literal $, $($Script:Port) interpolates.
  $script = @"
import socket
ESC, GS = 0x1B, 0x1D
b = bytearray()
b += bytes([ESC,0x40])
b += bytes([ESC,0x61,1]); b += bytes([ESC,0x21,0x30]); b += b'KIWI POS\n'
b += bytes([ESC,0x21,0x00]); b += b'Food Court Demo\n'
b += b'Av. Constitucion 123, Monterrey\n'; b += b'RFC: KPOS010101AAA\n'
b += bytes([ESC,0x61,0]); b += b'------------------------------------------------\n'
b += bytes([ESC,0x21,0x08]); b += b'Ticket #00042            16/05/2026 14:30\n'
b += bytes([ESC,0x21,0x00]); b += b'Cajero: Hector\n'
b += b'------------------------------------------------\n'
b += b'2x Hamburguesa Clasica            `$ 180.00\n'
b += b'1x Papas Grandes                  `$  65.00\n'
b += b'2x Refresco 600ml                 `$  70.00\n'
b += b'1x Aros de Cebolla                `$  55.00\n'
b += b'------------------------------------------------\n'
b += bytes([ESC,0x61,2])
b += b'Subtotal:   `$ 370.00\n'; b += b'IVA (16%):  `$  59.20\n'
b += bytes([ESC,0x21,0x18]); b += b'TOTAL:      `$ 429.20\n'
b += bytes([ESC,0x21,0x00]); b += bytes([ESC,0x61,1]); b += b'\n'
b += b'Pago: Tarjeta NetPay ****6411\n'; b += b'Autorizacion: 884213\n'
b += b'\n'; b += bytes([ESC,0x21,0x08]); b += b'Gracias por su compra\n'
b += bytes([ESC,0x21,0x00]); b += b'www.kiwipos.mx\n'
b += bytes([ESC,0x64,4]); b += bytes([GS,0x56,66,0])
s = socket.create_connection(('127.0.0.1', $($Script:Port)), timeout=5)
s.sendall(bytes(b))
s.shutdown(socket.SHUT_WR)
s.close()
print('[selftest] %d bytes sent' % len(b))
"@

  $tmp = Join-Path ([IO.Path]::GetTempPath()) ("pos_pdf_selftest_{0}.py" -f ([guid]::NewGuid()))
  Set-Content -Path $tmp -Value $script -Encoding UTF8
  try {
    $runArgs = $py.LaunchArgs + @($tmp)
    & $py.Exe @runArgs
  } finally {
    Remove-Item $tmp -ErrorAction SilentlyContinue
  }

  Start-Sleep -Seconds 1
  Write-Heading "Latest PDFs in $($Script:OutDir):"
  if (Test-Path $Script:OutDir) {
    Get-ChildItem $Script:OutDir -Filter 'ticket_*.pdf' -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Select-Object -First 3 |
      Format-Table LastWriteTime, Length, Name
  }
}

function Invoke-Status {
  Write-Host "Windows printer:"
  $p = Get-Printer -Name $Script:Queue -ErrorAction SilentlyContinue
  if ($p) { $p | Format-List Name, PortName, DriverName, PrinterStatus }
  else    { Write-Host "  (none; run: $PSCommandPath install)" }

  Write-Host "Printer port:"
  $pp = Get-PrinterPort -Name $Script:PortName -ErrorAction SilentlyContinue
  if ($pp) { $pp | Format-List Name, PrinterHostAddress, PortNumber }
  else     { Write-Host "  (none)" }

  Write-Host "Scheduled task '$($Script:TaskName)':"
  $t = Get-ScheduledTask -TaskName $Script:TaskName -ErrorAction SilentlyContinue
  if ($t) {
    $info = $t | Get-ScheduledTaskInfo
    Write-Host "  state         = $($t.State)"
    Write-Host "  last run time = $($info.LastRunTime)"
    Write-Host ("  last result   = 0x{0:X8}" -f $info.LastTaskResult)
  } else {
    Write-Host "  (not registered)"
  }

  Write-Host "Port $($Script:Port):"
  $c = Get-NetTCPConnection -LocalPort $Script:Port -State Listen -ErrorAction SilentlyContinue
  if ($c) { $c | Format-Table LocalAddress, LocalPort, OwningProcess }
  else    { Write-Host "  (not listening)" }

  Write-Host "Latest PDFs in $($Script:OutDir):"
  if (Test-Path $Script:OutDir) {
    Get-ChildItem $Script:OutDir -Filter 'ticket_*.pdf' -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending |
      Select-Object -First 10 |
      Format-Table LastWriteTime, Length, Name
  } else {
    Write-Host "  (no PDFs yet)"
  }

  Write-Host "Daemon log tail:"
  if (Test-Path $Script:DaemonLog) {
    Get-Content -Tail 8 $Script:DaemonLog
  } else {
    Write-Host "  (no log)"
  }
}

function Invoke-Remove {
  if (-not (Test-Admin)) {
    Write-Err "remove requires Administrator (to delete the Windows printer)."
    exit 1
  }
  Write-Heading "Unregistering scheduled task $($Script:TaskName)"
  Unregister-DaemonTask

  Write-Heading "Removing Windows printer + port"
  Remove-PosPrinter

  Write-Heading "Filter, daemon, venv y PDFs conservados en:"
  Write-Host "    $($Script:FilterDir)"
  Write-Host "    $($Script:OutDir)"
  Write-Host "    (Remove-Item -Recurse '$($Script:FilterDir)' para borrarlos)"
}

# ---- Dispatch ------------------------------------------------------------
switch ($Action) {
  'install'  { Invoke-Install }
  'selftest' { Invoke-Selftest }
  'status'   { Invoke-Status }
  'remove'   { Invoke-Remove }
  default {
    Write-Host "Usage: $PSCommandPath {install|selftest|status|remove}"
    exit 1
  }
}
