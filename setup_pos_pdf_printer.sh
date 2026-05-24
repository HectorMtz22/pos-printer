#!/usr/bin/env bash
#
# setup_pos_pdf_printer.sh
# ========================
# Crea una impresora virtual en macOS para PROBAR EL LAYOUT de tickets
# POS (Kiwi POS) generados como ESC/POS desde Flutter.
#
# Arquitectura (macOS 26 Tahoe-compatible):
#
#   Flutter / nc / lpr  --TCP-->  127.0.0.1:9100
#                                     |
#                                     v
#                          posprinterd.py  (LaunchAgent)
#                                     |
#                                     v
#                          escpos_to_pdf.py
#                                     |
#                                     v
#                          ~/pos_tickets_pdf/ticket_*.pdf
#
# Apple removio en macOS Tahoe los backends CUPS "pdf" y "file" y las
# colas raw, asi que la unica forma fiable de tener una impresora visible
# en "Ajustes del Sistema -> Impresoras y escaneres" es una cola socket://
# apuntando a un daemon local que recibe ESC/POS y produce un PDF.
#
# Para Flutter (flutter_thermal_printer/esc_pos_utils_plus) la ruta
# recomendada es CONECTAR DIRECTO a 127.0.0.1:9100 (modo "network
# printer"). La cola CUPS existe sobre todo para que aparezca en
# Impresoras y escaneres como sanity check.
#
# Uso:
#   chmod +x setup_pos_pdf_printer.sh
#   ./setup_pos_pdf_printer.sh install      # crea daemon + cola CUPS
#   ./setup_pos_pdf_printer.sh selftest     # imprime ticket de prueba
#   ./setup_pos_pdf_printer.sh status       # ver estado
#   ./setup_pos_pdf_printer.sh remove       # elimina daemon + cola
#
# Salida de los PDFs:  ~/pos_tickets_pdf/
#
set -euo pipefail

# Este script es exclusivo de macOS: depende de launchctl/LaunchAgents y de
# lpadmin/CUPS con backend socket://, propios de macOS.
if [ "$(uname -s)" != "Darwin" ]; then
  echo "ERROR: setup_pos_pdf_printer.sh solo funciona en macOS (Darwin)." >&2
  echo "       En Windows usa setup_pos_pdf_printer.ps1." >&2
  exit 1
fi

OUT_DIR="${HOME}/pos_tickets_pdf"
FILTER_DIR="${HOME}/.pos_pdf_filter"
FILTER_PY="${FILTER_DIR}/escpos_to_pdf.py"
DAEMON_PY="${FILTER_DIR}/posprinterd.py"
DAEMON_LOG="${FILTER_DIR}/posprinterd.log"
VENV_DIR="${FILTER_DIR}/.venv"
VENV_PY="${VENV_DIR}/bin/python3"
QUEUE="POS_PDF"
PORT=9101
LAUNCH_LABEL="com.kilo.posprinterd"
PLIST="${HOME}/Library/LaunchAgents/${LAUNCH_LABEL}.plist"

# ---------------------------------------------------------------------------
# Filtro: ESC/POS  ->  PDF  (renderiza estilo papel termico 80mm)
# Se invoca por el daemon o manualmente:
#   cat ticket.escpos | $VENV_PY $FILTER_PY
# ---------------------------------------------------------------------------
write_filter() {
  mkdir -p "${FILTER_DIR}"
  cat > "${FILTER_PY}" <<'PYEOF'
#!/usr/bin/env python3
"""
Convierte un flujo ESC/POS (stdin) a un PDF tipo ticket termico.

Usa reportlab, que mide el ancho REAL del texto en la fuente
(stringWidth), eliminando los problemas de metricas teoricas.
Renderiza a ancho de papel 80mm (o 58mm con --mm 58) de forma fiel.

Tambien renderiza imagenes raster ESC/POS (GS v 0), que es el formato
que emite esc_pos_utils_plus para logos/QR. Sin esto, los bytes del
bitmap se interpretaban como texto cp437 (cadena "rara").

Uso:
    cat ticket.escpos | python3 escpos_to_pdf.py
    cat ticket.escpos | python3 escpos_to_pdf.py --mm 58
"""
import sys
import os
import argparse
import datetime

ESC, GS, LF, CR, HT, FF = 0x1B, 0x1D, 0x0A, 0x0D, 0x09, 0x0C
OUT_DIR = os.path.expanduser("~/pos_tickets_pdf")


class Line:
    __slots__ = ("text", "align", "bold", "dw", "dh", "ul", "image")

    def __init__(self):
        self.text = ""
        self.align = "left"
        self.bold = self.dw = self.dh = self.ul = False
        # Si es una imagen raster: (width_bytes, height_px, mode, data)
        self.image = None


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
        if c == 0x76 and i + 2 < len(d) and d[i + 2] == 0x30:
            return self._raster(d, i)
        return i + 2

    def _raster(self, d, i):
        # GS v 0  m xL xH yL yH d1..dk   (Print raster bit image)
        #   d[i]=GS, d[i+1]=0x76 ('v'), d[i+2]=0x30 ('0')
        #   m=modo, ancho en bytes = xL+xH*256, alto en puntos = yL+yH*256
        hdr = i + 3
        if hdr + 5 > len(d):
            return len(d)  # truncado: consume el resto, no lo vuelques como texto
        m = d[hdr]
        width_bytes = d[hdr + 1] + d[hdr + 2] * 256
        height = d[hdr + 3] + d[hdr + 4] * 256
        start = hdr + 5
        size = width_bytes * height
        data = bytes(d[start:start + size])
        if self.cur.text:
            self._flush()
        ln = Line()
        ln.align = self.align
        ln.image = (width_bytes, height, m, data)
        self.lines.append(ln)
        return start + size


def build_pdf(lines, path, paper_mm=80):
    from reportlab.pdfgen import canvas
    from reportlab.pdfbase.pdfmetrics import stringWidth

    MM = 2.834645669  # 1 mm en puntos PDF
    PAGE_W = paper_mm * MM
    MARGIN = 5 * MM
    usable = PAGE_W - 2 * MARGIN

    # Elegir tamano de fuente base para que las columnas estandar
    # (48 en papel 80mm, 32 en 58mm) quepan EXACTAS, medido con la
    # fuente real via stringWidth.
    cols = 48 if paper_mm >= 80 else 32
    size = 12.0
    while size > 4:
        if stringWidth("X" * cols, "Courier", size) <= usable:
            break
        size -= 0.25
    base = size
    line_gap = base * 1.45

    # Paso de punto para imagenes raster: el ancho de referencia del cabezal
    # termico (512 puntos en 80mm, 384 en 58mm) se mapea al ancho util.
    ref_dots = 512 if paper_mm >= 80 else 384
    dot_pitch = usable / ref_dots

    total_h = MARGIN
    for ln in lines:
        if ln.image:
            _, h_px, m, _ = ln.image
            sy = 2 if m in (2, 3, 50, 51) else 1
            total_h += h_px * dot_pitch * sy + line_gap * 0.3
        else:
            total_h += line_gap * (1.9 if ln.dh else 1.0)
    total_h += MARGIN
    PAGE_H = max(120, total_h)

    c = canvas.Canvas(path, pagesize=(PAGE_W, PAGE_H))
    y = PAGE_H - MARGIN - base

    for ln in lines:
        if ln.image:
            w_bytes, h_px, m, data = ln.image
            w_px = w_bytes * 8
            px = dot_pitch * (2 if m in (1, 3, 49, 51) else 1)
            py = dot_pitch * (2 if m in (2, 3, 50, 51) else 1)
            img_w = w_px * px
            img_h = h_px * py

            if ln.align == "center":
                x0 = max(MARGIN, (PAGE_W - img_w) / 2)
            elif ln.align == "right":
                x0 = max(MARGIN, PAGE_W - img_w - MARGIN)
            else:
                x0 = MARGIN

            top = y + base
            c.saveState()
            c.setFillGray(0.0)
            # Dibuja cada fila como tramos (runs) de pixeles negros contiguos
            # para minimizar el numero de rectangulos en el PDF.
            for row in range(h_px):
                row_off = row * w_bytes
                ry = top - (row + 1) * py
                col = 0
                run = None
                for bi in range(w_bytes):
                    pos = row_off + bi
                    byte = data[pos] if pos < len(data) else 0
                    for bit in range(8):
                        if (byte >> (7 - bit)) & 1:
                            if run is None:
                                run = col
                        elif run is not None:
                            c.rect(x0 + run * px, ry,
                                   (col - run) * px, py, stroke=0, fill=1)
                            run = None
                        col += 1
                if run is not None:
                    c.rect(x0 + run * px, ry,
                           (col - run) * px, py, stroke=0, fill=1)
            c.restoreState()

            y -= img_h + line_gap * 0.3
            continue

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
    ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    path = os.path.join(OUT_DIR, "ticket_%s.pdf" % ts)
    build_pdf(p.lines, path, args.mm)
    try:
        os.system('open "%s" >/dev/null 2>&1' % path)
    except Exception:
        pass
    sys.stderr.write("[escpos_to_pdf] PDF generado: %s\n" % path)


if __name__ == "__main__":
    main()

PYEOF
  chmod +x "${FILTER_PY}"
}

# ---------------------------------------------------------------------------
# Daemon TCP en 127.0.0.1:9100 — recibe ESC/POS y lo pasa al filtro.
# ---------------------------------------------------------------------------
write_daemon() {
  mkdir -p "${FILTER_DIR}"
  cat > "${DAEMON_PY}" <<'PYEOF'
#!/usr/bin/env python3
"""
Daemon TCP estilo JetDirect: escucha en 127.0.0.1:9100, lee los bytes de
cada conexion hasta EOF y los pasa por escpos_to_pdf.py.

Es invocado por launchd (LaunchAgent com.kilo.posprinterd). Para uso
manual:
    PYTHONUNBUFFERED=1 ~/.pos_pdf_filter/.venv/bin/python3 \
        ~/.pos_pdf_filter/posprinterd.py
"""
import os
import socket
import subprocess
import sys
import threading
import time

HOST = "127.0.0.1"
PORT = int(os.environ.get("POSPRINTERD_PORT", "9100"))
FILTER_DIR = os.path.expanduser("~/.pos_pdf_filter")
VENV_PY = os.path.join(FILTER_DIR, ".venv", "bin", "python3")
FILTER = os.path.join(FILTER_DIR, "escpos_to_pdf.py")
IDLE_TIMEOUT = 2.0  # seg sin datos despues del primer byte = fin de job


def log(msg):
    sys.stderr.write("[posprinterd] %s\n" % msg)
    sys.stderr.flush()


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
        try:
            subprocess.run(
                [VENV_PY, FILTER],
                input=bytes(buf),
                check=False,
                timeout=30,
            )
        except Exception as e:
            log("filtro fallo: %s" % e)
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((HOST, PORT))
    s.listen(8)
    log("escuchando en %s:%d (filtro=%s)" % (HOST, PORT, FILTER))
    while True:
        c, a = s.accept()
        t = threading.Thread(target=handle, args=(c, a), daemon=True)
        t.start()


if __name__ == "__main__":
    main()
PYEOF
  chmod +x "${DAEMON_PY}"
}

# ---------------------------------------------------------------------------
# LaunchAgent plist
# ---------------------------------------------------------------------------
write_plist() {
  mkdir -p "${HOME}/Library/LaunchAgents"
  cat > "${PLIST}" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LAUNCH_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${VENV_PY}</string>
    <string>${DAEMON_PY}</string>
  </array>
  <key>KeepAlive</key><true/>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>POSPRINTERD_PORT</key><string>${PORT}</string>
  </dict>
  <key>StandardOutPath</key><string>${DAEMON_LOG}</string>
  <key>StandardErrorPath</key><string>${DAEMON_LOG}</string>
</dict>
</plist>
PLISTEOF
}

bootout_agent() {
  local uid; uid=$(id -u)
  launchctl bootout "gui/${uid}/${LAUNCH_LABEL}" 2>/dev/null || true
}

bootstrap_agent() {
  local uid; uid=$(id -u)
  launchctl bootstrap "gui/${uid}" "${PLIST}"
}

wait_for_port() {
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if lsof -nP -iTCP:${PORT} -sTCP:LISTEN >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.3
  done
  return 1
}

# ---------------------------------------------------------------------------
install() {
  # Suelta el puerto si ya teniamos un daemon viejo cargado.
  bootout_agent

  if lsof -nP -iTCP:${PORT} -sTCP:LISTEN >/dev/null 2>&1; then
    echo "==> AVISO: el puerto ${PORT} esta ocupado por otro proceso:"
    lsof -nP -iTCP:${PORT} -sTCP:LISTEN
    echo "    Libera el puerto o cambia PORT en este script."
    exit 1
  fi

  echo "==> Creando directorio de salida: ${OUT_DIR}"
  mkdir -p "${OUT_DIR}"

  echo "==> Preparando entorno virtual de Python en ${VENV_DIR}"
  if [ ! -x "${VENV_PY}" ]; then
    python3 -m venv "${VENV_DIR}"
  fi
  echo "==> Instalando 'reportlab' en el venv"
  "${VENV_PY}" -m pip install --quiet --upgrade pip
  "${VENV_PY}" -m pip install --quiet reportlab

  echo "==> Escribiendo filtro ESC/POS -> PDF"
  write_filter

  echo "==> Escribiendo daemon TCP (${LAUNCH_LABEL})"
  write_daemon

  echo "==> Instalando LaunchAgent ${PLIST}"
  write_plist
  bootstrap_agent

  echo "==> Esperando a que el daemon escuche en 127.0.0.1:${PORT}"
  if ! wait_for_port; then
    echo "    ERROR: el daemon no abrio el puerto. Revisa ${DAEMON_LOG}" >&2
    tail -n 40 "${DAEMON_LOG}" 2>/dev/null || true
    exit 1
  fi

  echo "==> (Re)creando cola CUPS ${QUEUE} -> socket://127.0.0.1:${PORT}"
  lpadmin -x "${QUEUE}" 2>/dev/null || true
  lpadmin -p "${QUEUE}" -E \
    -v "socket://127.0.0.1:${PORT}" \
    -m "drv:///sample.drv/generic.ppd" \
    -o printer-is-shared=false
  cupsenable "${QUEUE}" 2>/dev/null || true
  cupsaccept "${QUEUE}" 2>/dev/null || true

  cat <<EOF

================================================================
  LISTO.

    Daemon  : 127.0.0.1:${PORT}  (LaunchAgent ${LAUNCH_LABEL})
    Cola    : ${QUEUE}           (visible en Impresoras y escaneres)
    Salida  : ${OUT_DIR}/        (los PDFs se abren solos)
    Log     : ${DAEMON_LOG}

  PROBAR AHORA:
    ./setup_pos_pdf_printer.sh selftest

  DESDE FLUTTER (flutter_thermal_printer / esc_pos_utils_plus):
    conecta como impresora de red a  127.0.0.1:${PORT}
    (bypassea CUPS — es la ruta mas fiable para ESC/POS)

  DESDE CLI:
    cat ticket.escpos | nc 127.0.0.1 ${PORT}
    cat ticket.escpos | ${VENV_PY} ${FILTER_PY}
================================================================
EOF
}

selftest() {
  echo "==> Generando ticket de muestra y enviandolo a 127.0.0.1:${PORT}"
  if ! lsof -nP -iTCP:${PORT} -sTCP:LISTEN >/dev/null 2>&1; then
    echo "    El daemon no escucha. Ejecuta primero: $0 install" >&2
    exit 1
  fi
  python3 - <<PYEOF
import socket, sys
ESC, GS = 0x1B, 0x1D
b = bytearray()
b += bytes([ESC,0x40])
b += bytes([ESC,0x61,1]); b += bytes([ESC,0x21,0x30]); b += b"KIWI POS\n"
b += bytes([ESC,0x21,0x00]); b += b"Food Court Demo\n"
b += b"Av. Constitucion 123, Monterrey\n"; b += b"RFC: KPOS010101AAA\n"
b += bytes([ESC,0x61,0]); b += b"------------------------------------------------\n"
b += bytes([ESC,0x21,0x08]); b += b"Ticket #00042            16/05/2026 14:30\n"
b += bytes([ESC,0x21,0x00]); b += b"Cajero: Hector\n"
b += b"------------------------------------------------\n"
b += b"2x Hamburguesa Clasica            $ 180.00\n"
b += b"1x Papas Grandes                  $  65.00\n"
b += b"2x Refresco 600ml                 $  70.00\n"
b += b"1x Aros de Cebolla                $  55.00\n"
b += b"------------------------------------------------\n"
b += bytes([ESC,0x61,2])
b += b"Subtotal:   $ 370.00\n"; b += b"IVA (16%):  $  59.20\n"
b += bytes([ESC,0x21,0x18]); b += b"TOTAL:      $ 429.20\n"
b += bytes([ESC,0x21,0x00]); b += bytes([ESC,0x61,1]); b += b"\n"
b += b"Pago: Tarjeta NetPay ****6411\n"; b += b"Autorizacion: 884213\n"
b += b"\n"; b += bytes([ESC,0x21,0x08]); b += b"Gracias por su compra\n"
b += bytes([ESC,0x21,0x00]); b += b"www.kiwipos.mx\n"
b += bytes([ESC,0x64,4]); b += bytes([GS,0x56,66,0])
s = socket.create_connection(("127.0.0.1", ${PORT}), timeout=5)
s.sendall(bytes(b))
s.shutdown(socket.SHUT_WR)
s.close()
print("[selftest] %d bytes enviados" % len(b))
PYEOF
  # Dar tiempo al daemon a procesar
  sleep 1
  echo "==> Listo. Ultimos PDFs:"
  /bin/ls -lt "${OUT_DIR}" 2>/dev/null | head -3
}

status() {
  echo "Cola CUPS:"
  lpstat -p "${QUEUE}" 2>/dev/null || echo "  (no existe; corre: $0 install)"
  echo
  echo "Device URI:"
  lpstat -v "${QUEUE}" 2>/dev/null || true
  echo
  echo "LaunchAgent ${LAUNCH_LABEL}:"
  local uid; uid=$(id -u)
  launchctl print "gui/${uid}/${LAUNCH_LABEL}" 2>/dev/null \
    | grep -E "^[[:space:]]*(state|pid|program|last exit code)[[:space:]]*=" \
    || echo "  (no cargado)"
  echo
  echo "Puerto ${PORT}:"
  lsof -nP -iTCP:${PORT} -sTCP:LISTEN 2>/dev/null \
    || echo "  (no escuchando)"
  echo
  echo "Ultimos PDFs en ${OUT_DIR}:"
  /bin/ls -lt "${OUT_DIR}" 2>/dev/null | head -10 \
    || echo "  (ninguno aun)"
  echo
  echo "Tail del log del daemon:"
  tail -n 8 "${DAEMON_LOG}" 2>/dev/null || echo "  (sin log)"
}

remove() {
  echo "==> Eliminando cola CUPS ${QUEUE}"
  lpadmin -x "${QUEUE}" 2>/dev/null || true

  echo "==> Desinstalando LaunchAgent ${LAUNCH_LABEL}"
  local uid; uid=$(id -u)
  launchctl bootout "gui/${uid}/${LAUNCH_LABEL}" 2>/dev/null || true
  rm -f "${PLIST}"

  echo "==> Filtro, daemon, venv y PDFs conservados en:"
  echo "    ${FILTER_DIR}"
  echo "    ${OUT_DIR}"
  echo "    (borralos manualmente si quieres: rm -rf ${FILTER_DIR})"
}

case "${1:-}" in
  install)  install ;;
  selftest) selftest ;;
  status)   status ;;
  remove)   remove ;;
  *)
    echo "Uso: $0 {install|selftest|status|remove}"
    exit 1
    ;;
esac
