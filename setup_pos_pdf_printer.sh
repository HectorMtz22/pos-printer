#!/usr/bin/env bash
#
# setup_pos_pdf_printer.sh
# ========================
# Crea una impresora virtual en macOS para PROBAR EL LAYOUT de tickets
# POS (Kiwi POS) generados como ESC/POS desde Flutter.
#
# Crea DOS colas, para cubrir ambos escenarios:
#
#   1) "POS_PDF_Raw"  -> cola RAW que captura los bytes ESC/POS tal cual
#                        y un filtro Python los convierte a un PDF visual
#                        (simula el papel térmico). Esta es la que usas
#                        con flutter_thermal_printer / esc_pos_utils_plus.
#
#   2) "POS_PDF_Doc"  -> impresora PDF nativa de macOS, por si en algún
#                        momento imprimes un PDF/render normal desde la app.
#
# Uso:
#   chmod +x setup_pos_pdf_printer.sh
#   ./setup_pos_pdf_printer.sh install      # crea las colas
#   ./setup_pos_pdf_printer.sh status       # ver estado
#   ./setup_pos_pdf_printer.sh remove       # elimina las colas
#
# Salida de los PDFs:  ~/pos_tickets_pdf/
#
set -euo pipefail

OUT_DIR="${HOME}/pos_tickets_pdf"
FILTER_DIR="${HOME}/.pos_pdf_filter"
FILTER_PY="${FILTER_DIR}/escpos_to_pdf.py"
VENV_DIR="${FILTER_DIR}/.venv"
VENV_PY="${VENV_DIR}/bin/python3"
RAW_QUEUE="POS_PDF_Raw"
DOC_QUEUE="POS_PDF_Doc"

# ---------------------------------------------------------------------------
# Filtro: ESC/POS  ->  PDF  (renderiza estilo papel térmico 80mm)
# Se invoca por CUPS o manualmente:  python3 escpos_to_pdf.py < bytes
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
install() {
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

  echo "==> Creando cola PDF nativa de macOS (${DOC_QUEUE})"
  # backend pdf nativo de macOS; driver genérico Generic PostScript
  lpadmin -p "${DOC_QUEUE}" -E \
    -v "pdf://${OUT_DIR}" \
    -m "drv:///sample.drv/generic.ppd" \
    -o printer-is-shared=false 2>/dev/null || \
  lpadmin -p "${DOC_QUEUE}" -E \
    -v "pdf://${OUT_DIR}" \
    -P /System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/PrintCore.framework/Resources/Generic.ppd \
    -o printer-is-shared=false 2>/dev/null || \
  echo "   (aviso: cola PDF nativa no creada; usa la RAW para ESC/POS)"

  echo "==> Creando cola RAW para ESC/POS (${RAW_QUEUE})"
  # cola raw que vuelca a archivo; el watcher la procesa con el filtro
  RAW_SPOOL="${HOME}/.pos_raw_spool"
  mkdir -p "${RAW_SPOOL}"
  lpadmin -p "${RAW_QUEUE}" -E \
    -v "file://${RAW_SPOOL}/last.escpos" \
    -m raw \
    -o printer-is-shared=false \
    -o raw=true 2>/dev/null || \
  lpadmin -p "${RAW_QUEUE}" -E \
    -v "file://${RAW_SPOOL}/last.escpos" \
    -o printer-is-shared=false 2>/dev/null

  cupsenable "${RAW_QUEUE}" 2>/dev/null || true
  cupsaccept "${RAW_QUEUE}" 2>/dev/null || true
  cupsenable "${DOC_QUEUE}" 2>/dev/null || true
  cupsaccept "${DOC_QUEUE}" 2>/dev/null || true

  # Permitir backend file:// (CUPS lo bloquea por defecto)
  if ! grep -q "FileDevice Yes" /etc/cups/cups-files.conf 2>/dev/null; then
    echo "==> Habilitando FileDevice en CUPS (requiere sudo)"
    echo "FileDevice Yes" | sudo tee -a /etc/cups/cups-files.conf >/dev/null
    sudo launchctl stop org.cups.cupsd 2>/dev/null || true
    sudo launchctl start org.cups.cupsd 2>/dev/null || true
  fi

  cat <<EOF

================================================================
  LISTO. Colas creadas:

    ${RAW_QUEUE}   <- usa ESTA con flutter_thermal_printer (ESC/POS)
    ${DOC_QUEUE}   <- para imprimir PDF/render normal desde la app

  PDFs de salida:  ${OUT_DIR}/   (se abren solos al imprimir)

  PROBAR AHORA con un ticket de muestra:
    ./setup_pos_pdf_printer.sh selftest

  Desde Flutter, imprime a la cola "${RAW_QUEUE}" o, para layout,
  envia los bytes ESC/POS directo al filtro (usa el python del venv):
    cat ticket.escpos | ${VENV_PY} ${FILTER_PY}
================================================================
EOF
}

selftest() {
  echo "==> Generando ticket de muestra y convirtiendo a PDF"
  if [ ! -x "${VENV_PY}" ]; then
    echo "    venv no encontrado en ${VENV_DIR}. Ejecuta primero: $0 install" >&2
    exit 1
  fi
  python3 - <<'PYEOF' | "${VENV_PY}" "${FILTER_PY}"
import sys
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
sys.stdout.buffer.write(bytes(b))
PYEOF
  echo "==> Listo. Revisa el PDF en ${OUT_DIR}/"
}

status() {
  echo "Colas:"
  lpstat -p "${RAW_QUEUE}" "${DOC_QUEUE}" 2>/dev/null || true
  echo
  echo "PDFs generados:"
  ls -lt "${OUT_DIR}" 2>/dev/null | head -10 || echo "  (ninguno aun)"
}

remove() {
  echo "==> Eliminando colas"
  lpadmin -x "${RAW_QUEUE}" 2>/dev/null || true
  lpadmin -x "${DOC_QUEUE}" 2>/dev/null || true
  echo "==> Filtro y PDFs conservados en ${OUT_DIR} y ${FILTER_DIR}"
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
