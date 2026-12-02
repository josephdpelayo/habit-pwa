#!/usr/bin/env python3
"""Los QR de la pantalla del gym, uno por aviso de la esquina:
  qr-pantalla.svg → HABIT → Pantalla del gym (?pantalla=1)
  qr-reservar.svg → HABIT → Reservar (?reservar=1)
  qr-david.svg    → HABIT → Inicio, en Entrena con David (?david=1)

Un QR no cambia mientras no cambie la dirección, así que se generan una vez y se sirven como
archivos, sin librerías en la tele. Este script es el generador (QR estándar ISO 18004, modo
byte, corrección M), escrito aquí para no depender de un paquete:

    python3 scripts/make-qr.py            # escribe los tres en icons/

scripts/check-screen.js comprueba que cada SVG diga su dirección de QRS; para comprobar que se
lee, en Chrome: new BarcodeDetector({formats:['qr_code']}).detect(img).
"""
import os

BASE = 'https://www.habittraininghub.app/app'
QRS = [
    ('qr-pantalla.svg', BASE + '?pantalla=1'),
    ('qr-reservar.svg', BASE + '?reservar=1'),
    ('qr-david.svg', BASE + '?david=1'),
]
ICONS = os.path.join(os.path.dirname(__file__), '..', 'icons')

# Versiones 1–6 con corrección M: (bloques, datos por bloque, corrección por bloque).
BLOCKS_M = {1: (1, 16, 10), 2: (1, 28, 16), 3: (1, 44, 26), 4: (2, 32, 18), 5: (2, 43, 24), 6: (4, 27, 16)}
ALIGN = {1: [], 2: [6, 18], 3: [6, 22], 4: [6, 26], 5: [6, 30], 6: [6, 34]}
REMAINDER = {1: 0, 2: 7, 3: 7, 4: 7, 5: 7, 6: 7}
ECL_M_BITS = 0


def gf_mul(x, y):
    z = 0
    for i in reversed(range(8)):
        z = (z << 1) ^ ((z >> 7) * 0x11D)
        z ^= ((y >> i) & 1) * x
    return z & 0xFF


def rs_divisor(degree):
    result = [0] * (degree - 1) + [1]
    root = 1
    for _ in range(degree):
        for j in range(degree):
            result[j] = gf_mul(result[j], root)
            if j + 1 < degree:
                result[j] ^= result[j + 1]
        root = gf_mul(root, 0x02)
    return result


def rs_remainder(data, divisor):
    result = [0] * len(divisor)
    for b in data:
        factor = b ^ result.pop(0)
        result.append(0)
        for i, coef in enumerate(divisor):
            result[i] ^= gf_mul(coef, factor)
    return result


def encode(text):
    data = text.encode('utf-8')
    for version in sorted(BLOCKS_M):
        nb, dlen, elen = BLOCKS_M[version]
        if 4 + 8 + len(data) * 8 <= nb * dlen * 8:
            break
    else:
        raise ValueError('dirección demasiado larga para este generador')
    bits = [0, 1, 0, 0] + [(len(data) >> i) & 1 for i in reversed(range(8))]
    for b in data:
        bits += [(b >> i) & 1 for i in reversed(range(8))]
    cap = nb * dlen * 8
    bits += [0] * min(4, cap - len(bits))
    bits += [0] * (-len(bits) % 8)
    words = [int(''.join(map(str, bits[i:i + 8])), 2) for i in range(0, len(bits), 8)]
    pad = 0xEC
    while len(words) < nb * dlen:
        words.append(pad)
        pad ^= 0xEC ^ 0x11
    blocks = [words[i * dlen:(i + 1) * dlen] for i in range(nb)]
    div = rs_divisor(elen)
    eccs = [rs_remainder(b, div) for b in blocks]
    out = [b[i] for i in range(dlen) for b in blocks] + [e[i] for i in range(elen) for e in eccs]
    return version, out


def build(text):
    version, codewords = encode(text)
    size = 17 + 4 * version
    mod = [[False] * size for _ in range(size)]
    fn = [[False] * size for _ in range(size)]

    def setf(x, y, dark):
        mod[y][x] = dark
        fn[y][x] = True

    for i in range(size):  # líneas de tiempo
        setf(6, i, i % 2 == 0)
        setf(i, 6, i % 2 == 0)
    for cx, cy in ((3, 3), (size - 4, 3), (3, size - 4)):  # los tres cuadros de las esquinas
        for dy in range(-4, 5):
            for dx in range(-4, 5):
                x, y = cx + dx, cy + dy
                if 0 <= x < size and 0 <= y < size:
                    setf(x, y, max(abs(dx), abs(dy)) not in (2, 4))
    pos = ALIGN[version]
    for i, ay in enumerate(pos):  # alineación
        for j, ax in enumerate(pos):
            if (i == 0 and j == 0) or (i == 0 and j == len(pos) - 1) or (i == len(pos) - 1 and j == 0):
                continue
            for dy in range(-2, 3):
                for dx in range(-2, 3):
                    setf(ax + dx, ay + dy, max(abs(dx), abs(dy)) != 1)

    def format_bits(mask):
        data = ECL_M_BITS << 3 | mask
        rem = data
        for _ in range(10):
            rem = (rem << 1) ^ ((rem >> 9) * 0x537)
        bits = (data << 10 | rem) ^ 0x5412
        g = lambda i: (bits >> i) & 1 == 1
        for i in range(6):
            setf(8, i, g(i))
        setf(8, 7, g(6))
        setf(8, 8, g(7))
        setf(7, 8, g(8))
        for i in range(9, 15):
            setf(14 - i, 8, g(i))
        for i in range(8):
            setf(size - 1 - i, 8, g(i))
        for i in range(8, 15):
            setf(8, size - 15 + i, g(i))
        setf(8, size - 8, True)

    format_bits(0)  # reserva el lugar

    bitlist = []
    for w in codewords:
        bitlist += [(w >> i) & 1 for i in reversed(range(8))]
    bitlist += [0] * REMAINDER[version]
    k = 0
    right = size - 1
    while right >= 1:
        if right == 6:
            right = 5
        for vert in range(size):
            for j in range(2):
                x = right - j
                upward = ((right + 1) & 2) == 0
                y = size - 1 - vert if upward else vert
                if not fn[y][x] and k < len(bitlist):
                    mod[y][x] = bitlist[k] == 1
                    k += 1
        right -= 2

    masks = [
        lambda x, y: (x + y) % 2 == 0,
        lambda x, y: y % 2 == 0,
        lambda x, y: x % 3 == 0,
        lambda x, y: (x + y) % 3 == 0,
        lambda x, y: (x // 3 + y // 2) % 2 == 0,
        lambda x, y: x * y % 2 + x * y % 3 == 0,
        lambda x, y: (x * y % 2 + x * y % 3) % 2 == 0,
        lambda x, y: ((x + y) % 2 + x * y % 3) % 2 == 0,
    ]

    def apply(mask):
        for y in range(size):
            for x in range(size):
                if not fn[y][x] and masks[mask](x, y):
                    mod[y][x] = not mod[y][x]

    def penalty():
        p = 0
        for grid in (mod, [list(c) for c in zip(*mod)]):
            for row in grid:
                run, prev = 0, None
                for v in row + [None]:
                    if v == prev:
                        run += 1
                    else:
                        if run >= 5:
                            p += 3 + run - 5
                        run, prev = 1, v
        for y in range(size - 1):
            for x in range(size - 1):
                if mod[y][x] == mod[y][x + 1] == mod[y + 1][x] == mod[y + 1][x + 1]:
                    p += 3
        dark = sum(v for row in mod for v in row)
        p += abs(dark * 20 - size * size * 10) // (size * size) * 10
        return p

    best = None
    for m in range(8):
        apply(m)
        format_bits(m)
        p = penalty()
        if best is None or p < best[0]:
            best = (p, m)
        apply(m)  # deshacer (la máscara es su propia inversa)
    apply(best[1])
    format_bits(best[1])
    return mod


def svg(mod, url, quiet=4):
    size = len(mod)
    n = size + quiet * 2
    path = ''.join('M%d %dh1v1h-1z' % (x + quiet, y + quiet)
                   for y in range(size) for x in range(size) if mod[y][x])
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges">'
            '<title>%s</title><rect width="%d" height="%d" fill="#fff"/>'
            '<path fill="#060607" d="%s"/></svg>\n') % (n, n, url, n, n, path)


if __name__ == '__main__':
    for name, url in QRS:
        out = os.path.normpath(os.path.join(ICONS, name))
        with open(out, 'w') as f:
            f.write(svg(build(url), url))
        print('escrito', out, 'para', url)
