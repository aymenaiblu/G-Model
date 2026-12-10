"""Builds a sample report with docx_ref.py (same parts as Engine/ReportDOCX.swift), opens it with python-docx and
converts it with LibreOffice. Needs pillow, python-docx and LibreOffice (soffice)."""
import datetime, subprocess, docx
from PIL import Image
from docx_ref import build
img = Image.new('RGB', (1200, 600), (46, 107, 78))
blocks = [('title', 'Method report — test & check', 'G-Model · Developed by Aymen Aiblu'),
          ('heading', '1. Input'), ('paragraph', 'Text with <angle brackets>, "quotes" & ampersands; ünïcödé — ° ′'),
          ('bullets', ['First', 'Second']),
          ('table', [['Step', 'Seconds', 'Note'], ['Extract features', '12.3', 'ok'], ['Sparse', '45.0', 'long ' * 20]], [3, 1, 4]),
          ('figure', img, 'Figure 1. A test figure.'), ('note', 'A note.'), ('subheading', '1.1 Details')]
data = build('Method report', blocks, 'G-Model', 'Developed by Aymen Aiblu', datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
open('sample.docx', 'wb').write(data)
d = docx.Document('sample.docx')
assert len(d.tables) == 1 and len(d.inline_shapes) == 1
assert [p.style.name for p in d.paragraphs][:3] == ['Title', 'Subtitle', 'Heading 1']
print('python-docx: OK', len(d.paragraphs), 'paragraphs, 1 table, 1 figure')
r = subprocess.run(['soffice', '--headless', '--convert-to', 'pdf', 'sample.docx'], capture_output=True, timeout=120)
print('LibreOffice:', 'OK' if r.returncode == 0 else r.stderr.decode()[:200])
