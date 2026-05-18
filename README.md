# pos-printer

Virtual ESC/POS printer for macOS that renders thermal POS tickets (Kiwi POS, Flutter `flutter_thermal_printer` / `esc_pos_utils_plus`, etc.) as PDFs — so you can iterate on ticket layouts without a physical thermal printer.

macOS Tahoe (26) removed the CUPS `pdf` and `file` backends and raw queues, so the only reliable way to keep a printer visible under **System Settings → Printers & Scanners** is a `socket://` queue pointing at a local daemon. This repo installs that daemon plus the CUPS queue.

## Architecture

```
Flutter / nc / lpr  --TCP-->  127.0.0.1:9100
                                  |
                                  v
                       posprinterd.py  (LaunchAgent)
                                  |
                                  v
                       escpos_to_pdf.py
                                  |
                                  v
                       ~/pos_tickets_pdf/ticket_*.pdf
```

The ESC/POS parser is intentionally tolerant: it handles the common control codes (align, bold, double width/height, underline, cut, line feeds) and ignores the rest. Layout fidelity comes from measuring real glyph widths with reportlab's `stringWidth` and sizing the base Courier font so a standard 48-col (80mm) or 32-col (58mm) line fits exactly inside the usable paper width.

## Requirements

- macOS (designed for and tested on macOS 26 Tahoe; should work on earlier versions too)
- Python 3 (system `python3` is fine — a venv is created under `~/.pos_pdf_filter/.venv`)
- `reportlab` (installed automatically into the venv)

## Install

```sh
chmod +x setup_pos_pdf_printer.sh
./setup_pos_pdf_printer.sh install
```

This will:

1. Create `~/pos_tickets_pdf/` for the generated PDFs.
2. Create a Python venv at `~/.pos_pdf_filter/.venv` and install `reportlab`.
3. Drop the filter (`escpos_to_pdf.py`) and the daemon (`posprinterd.py`) under `~/.pos_pdf_filter/`.
4. Install a LaunchAgent (`com.kilo.posprinterd`) that keeps the daemon listening on `127.0.0.1:9100`.
5. (Re)create a CUPS queue called `POS_PDF` pointing at `socket://127.0.0.1:9100`.

## Use

**From Flutter** (`flutter_thermal_printer` / `esc_pos_utils_plus`) — the recommended path:

Connect as a **network printer** to `127.0.0.1:9100`. This bypasses CUPS entirely and is the most reliable transport for raw ESC/POS.

**From the CLI:**

```sh
cat ticket.escpos | nc 127.0.0.1 9100
# or, skipping the daemon entirely:
cat ticket.escpos | ~/.pos_pdf_filter/.venv/bin/python3 ~/.pos_pdf_filter/escpos_to_pdf.py
```

**From the CUPS queue** (mostly there as a sanity check that the printer shows up in System Settings):

```sh
lpr -P POS_PDF ticket.escpos
```

Each job produces a timestamped PDF in `~/pos_tickets_pdf/` and `open`s it automatically.

## Commands

```sh
./setup_pos_pdf_printer.sh install      # daemon + CUPS queue
./setup_pos_pdf_printer.sh selftest     # send a sample ticket
./setup_pos_pdf_printer.sh status       # daemon, port, queue, recent PDFs, log tail
./setup_pos_pdf_printer.sh remove       # remove queue + LaunchAgent (keeps filter + PDFs)
```

`remove` leaves `~/.pos_pdf_filter/` and `~/pos_tickets_pdf/` in place; delete them by hand if you want a full uninstall.

## Paper width

Default is 80mm (48 columns). For 58mm rolls (32 columns), invoke the filter directly with `--mm 58`:

```sh
cat ticket.escpos | ~/.pos_pdf_filter/.venv/bin/python3 ~/.pos_pdf_filter/escpos_to_pdf.py --mm 58
```

The daemon path is fixed to 80mm; edit `posprinterd.py` if you want a different default.

## Troubleshooting

- **Port 9100 busy** — `install` will refuse to overwrite. `lsof -nP -iTCP:9100 -sTCP:LISTEN` to find the culprit, or change `PORT` at the top of `setup_pos_pdf_printer.sh`.
- **Daemon not listening** — check `~/.pos_pdf_filter/posprinterd.log` and `./setup_pos_pdf_printer.sh status`.
- **PDFs not opening** — they're still saved to `~/pos_tickets_pdf/`; `open` just may be blocked. Open the directory in Finder.
