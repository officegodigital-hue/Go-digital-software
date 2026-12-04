from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent
ASSETS = ROOT / "tmp" / "pdfs" / "source-assets"
OUT = ROOT / "output" / "invoice-images"
OUT.mkdir(parents=True, exist_ok=True)

W, H = 1240, 1754
BLUE = "#0b66c3"
BLACK = "#202020"
GRAY = "#616161"

font_dir = Path("C:/Windows/Fonts")
REG = font_dir / "arial.ttf"
BOLD = font_dir / "arialbd.ttf"

def font(size, bold=False):
    return ImageFont.truetype(str(BOLD if bold else REG), size)

def text(draw, xy, value, size=23, bold=False, fill=BLACK, anchor=None):
    draw.text(xy, value, font=font(size, bold), fill=fill, anchor=anchor)

def wrapped(draw, x, y, value, width, size=21, leading=29, bold=False, fill=BLACK):
    words, line, lines = value.split(), "", []
    for word in words:
        test = (line + " " + word).strip()
        if draw.textbbox((0, 0), test, font=font(size, bold))[2] > width and line:
            lines.append(line); line = word
        else:
            line = test
    if line: lines.append(line)
    for i, line in enumerate(lines): text(draw, (x, y + i * leading), line, size, bold, fill)
    return y + len(lines) * leading

def base():
    page = Image.new("RGB", (W, H), "white")
    # Preserve the exact source letterhead artwork.
    header = Image.open(ASSETS / "page1-Image1.jpg").convert("RGB")
    footer = Image.open(ASSETS / "page1-Image2.jpg").convert("RGB")
    page.paste(header.resize((W - 34, 194)), (17, 12))
    page.paste(footer.resize((W - 34, 216)), (17, H - 235))
    return page, ImageDraw.Draw(page)

def line(draw, y): draw.line((65, y, W - 65, y), fill=BLUE, width=2)
def box(draw, x1, y1, x2, y2, width=2): draw.rectangle((x1, y1, x2, y2), outline=BLUE, width=width)

def page1():
    p, d = base()
    text(d, (W // 2, 240), "TAX INVOICE", 35, True, BLUE, "mm")
    text(d, (720, 286), "Invoice No.", 19, True); text(d, (950, 286), "INV-2026-001", 19)
    text(d, (720, 318), "Invoice Date", 19, True); text(d, (950, 318), "DD/MM/YYYY", 19)
    text(d, (720, 350), "Quotation Ref.", 19, True); text(d, (950, 350), "260401601", 19)
    text(d, (90, 302), "TO", 22, True, BLUE)
    text(d, (145, 342), "IND HYDRAULICS, CHENNAI", 24, True)
    # Table heading
    y = 410; cols = [65, 140, 800, 870, 1010, 1175]
    d.rectangle((65, y, 1175, y + 42), fill=BLUE)
    headers = ["S No", "DESCRIPTION", "QTY", "RATE", "AMOUNT"]
    for x, label in zip(cols[:-1], headers): text(d, (x + 10, y + 10), label, 17, True, "white")
    y2 = 910
    box(d, 65, y, 1175, y2)
    for x in cols[1:-1]: d.line((x, y, x, y2), fill=BLUE, width=2)
    text(d, (94, 472), "1", 22)
    scope = ["Customized software development as per approved Scope of Work", "1. Web & Android application", "2. CRM Telemarketing App", "3. Role-based approval and access", "4. Sales, Rental and Service modules", "5. Rental renewal and service maintenance", "6. Lead and payment follow-up management", "7. Notification alerts", "8. Quotation, PI and Invoice", "9. Accounts payment details and share options", "10. Masters module and rental stock", "11. Project completion: 10 weeks", "12. 12 months free support"]
    yy = 455
    for i, item in enumerate(scope):
        yy = wrapped(d, 160, yy, item, 615, 19, 26, i == 0) + 3
    text(d, (830, 472), "1", 22, False, BLACK, "mm")
    text(d, (940, 472), "2,25,000", 21, False, BLACK, "mm")
    text(d, (1092, 472), "2,25,000", 21, False, BLACK, "mm")
    d.rectangle((800, 935, 1175, 982), fill=BLUE)
    text(d, (820, 948), "TOTAL AMOUNT", 19, True, "white")
    text(d, (1150, 948), "2,25,000", 20, True, "white", "ra")
    text(d, (65, 1025), "Note", 22, True, BLUE)
    text(d, (65, 1060), "All prices mentioned above are excluding GST.", 20)
    text(d, (65, 1100), "BANK ACCOUNT DETAILS", 21, True, BLUE)
    text(d, (65, 1135), "NAME: GO DIGITAL    BANK: IDFC FIRST BANK    A/C NO: 10075087276", 18)
    text(d, (65, 1165), "BRANCH: KILPAUK    IFSC: IDFB0080121", 18)
    return p

def page2():
    p, d = base()
    text(d, (W // 2, 255), "Terms & Conditions", 34, True, BLUE, "mm")
    terms = [
        "Project development cost covers development and first-time implementation only.",
        "Yearly project maintenance is separate from the development cost.",
        "The agreed advance must be paid before project work begins.",
        "Completed working project will be delivered within 10 weeks from advance payment and receipt of required client inputs.",
        "Remaining payments must be made according to the approved payment schedule.",
        "The project will not go live until the outstanding payment is received.",
        "Features outside the initially approved Scope of Work will be treated as paid add-ons.",
        "Domain and hosting renewal will be paid by the client.",
        "Android and iOS membership charges are excluded.",
        "SMS, payment gateway, WhatsApp API and other third-party API charges are payable separately, if required.",
        "Yearly maintenance is 15% of total project cost after the free-support period.",
        "All prices are exclusive of GST."
    ]
    y = 330
    for item in terms:
        y = wrapped(d, 105, y, "•  " + item, 1020, 22, 31) + 16
    text(d, (105, 1165), "Acceptance", 23, True, BLUE)
    text(d, (105, 1208), "I/We accept all the above Terms & Conditions.", 21)
    d.line((150, 1335, 450, 1335), fill=BLACK, width=2)
    d.line((760, 1335, 1060, 1335), fill=BLACK, width=2)
    text(d, (300, 1350), "Client Sign", 18, False, BLACK, "ma")
    text(d, (910, 1350), "Manager Sign", 18, False, BLACK, "ma")
    return p

def page3():
    p, d = base()
    text(d, (W // 2, 250), "Advance Payment Voucher", 34, True, BLUE, "mm")
    fields = ["Total Project Cost", "Advance Payment", "Paid Amount (In words)", "Balance Amount", "Date", "Name of Client", "Company Name"]
    y = 330
    for label in fields:
        text(d, (140, y), label, 21)
        d.line((480, y + 27, 1080, y + 27), fill=GRAY, width=1)
        y += 54
    d.line((155, 755, 440, 755), fill=BLACK, width=2); d.line((800, 755, 1080, 755), fill=BLACK, width=2)
    text(d, (298, 770), "[Client Sign]", 18, False, BLACK, "ma"); text(d, (940, 770), "[Manager Sign]", 18, False, BLACK, "ma")
    text(d, (W // 2, 845), "PAYMENT TERMS", 28, True, BLUE, "mm")
    cols = [65, 135, 765, 930, 1175]; y = 885
    d.rectangle((65, y, 1175, y + 42), fill=BLUE)
    for x, h in zip(cols[:-1], ["TERM", "DESCRIPTIONS", "PERCENTAGE", "AMOUNT"]): text(d, (x + 10, y + 10), h, 17, True, "white")
    rows = [("1", "Advance - Project initiation", "14.285%", "30,000"), ("2", "1st development milestone", "14.285%", "30,000"), ("3", "2nd development milestone", "14.285%", "30,000"), ("4", "3rd development milestone", "14.285%", "30,000"), ("5", "4th development milestone", "14.285%", "30,000"), ("6", "Testing and UAT", "14.285%", "30,000"), ("7", "Deployment readiness", "14.285%", "30,000"), ("8", "Final handover and go-live", "4.762%", "15,000")]
    yy = y + 42
    for r in rows:
        box(d, 65, yy, 1175, yy + 48, 1)
        for x in cols[1:-1]: d.line((x, yy, x, yy+48), fill=BLUE, width=1)
        text(d, (100, yy+13), r[0], 18, False, BLACK, "ma")
        text(d, (150, yy+13), r[1], 18)
        text(d, (847, yy+13), r[2], 18, False, BLACK, "ma")
        text(d, (1053, yy+13), r[3], 18, False, BLACK, "ma")
        yy += 48
    d.rectangle((65, yy, 1175, yy + 47), fill=BLUE)
    text(d, (745, yy+13), "TOTAL", 18, True, "white", "ra"); text(d, (1053, yy+13), "2,25,000", 18, True, "white", "ma")
    return p

for name, make in [("01-tax-invoice", page1), ("02-terms-and-conditions", page2), ("03-advance-payment-voucher", page3)]:
    make().save(OUT / f"{name}.png")
