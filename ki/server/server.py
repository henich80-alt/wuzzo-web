# -*- coding: utf-8 -*-
"""
Wuzzo Freistell-Server – Profi-Ausschneiden (BiRefNet, Lizenz MIT) auf Oracle Always Free
- Nur angemeldete Wuzzo-Nutzer mit Premium/VIP (Supabase prüft Anmeldung + Tageslimit)
- Foto wird NUR im Arbeitsspeicher verarbeitet und nie gespeichert
- Eine Aufgabe nach der anderen (Warteschlange), damit der Gratis-Server nicht überläuft
- Aktualisiert sich selbst von https://wuzzo.de/ki/server/server.py
"""
import asyncio, gc, io, os, time
import httpx
import onnxruntime as ort
from fastapi import FastAPI, File, Header, HTTPException, UploadFile
from fastapi.responses import Response
from PIL import Image, ImageOps
from rembg import new_session, remove

VERSION = "1.0"
SUPABASE_URL = os.environ.get("SUPABASE_URL", "https://hbusxiioorpsskzvjxza.supabase.co")
SUPABASE_ANON = os.environ["SUPABASE_ANON_KEY"]          # öffentlicher Schlüssel der App
MAX_SEITE = int(os.environ.get("MAX_SEITE", "1600"))
MAX_BYTES = 12 * 1024 * 1024

opt = ort.SessionOptions()
opt.enable_cpu_mem_arena = False
opt.enable_mem_pattern = False
SITZUNG = new_session("birefnet-general", sess_opts=opt)   # einmal laden, bleibt im Speicher
SPERRE = asyncio.Semaphore(1)
WARTEND = 0
FERTIG = 0
GESTARTET = time.time()
app = FastAPI(title="Wuzzo Freistellen")


async def _pruefen(auth: str | None) -> dict:
    """Anmeldung + Tageslimit (⭐ Premium 30, 👑 VIP 100) über Supabase prüfen."""
    if not auth or not auth.lower().startswith("bearer "):
        raise HTTPException(401, "Bitte anmelden")
    async with httpx.AsyncClient(timeout=10) as c:
        r = await c.post(f"{SUPABASE_URL}/rest/v1/rpc/cut_quota",
                         headers={"Authorization": auth, "apikey": SUPABASE_ANON, "Content-Type": "application/json"},
                         json={})
    if r.status_code != 200:
        raise HTTPException(401, "Anmeldung ungültig")
    q = r.json() or {}
    if not q.get("ok"):
        grund = q.get("grund")
        raise HTTPException(402 if grund == "premium" else 429 if grund == "limit" else 401, grund or "nein")
    return q


def _freistellen(daten: bytes) -> bytes:
    bild = ImageOps.exif_transpose(Image.open(io.BytesIO(daten))).convert("RGB")
    groesse = bild.size
    if max(bild.size) > MAX_SEITE:
        f = MAX_SEITE / max(bild.size)
        bild = bild.resize((round(bild.width * f), round(bild.height * f)), Image.LANCZOS)
    alpha = remove(bild, session=SITZUNG, only_mask=True)
    if alpha.size != groesse:
        alpha = alpha.resize(groesse, Image.LANCZOS)
    out = io.BytesIO()
    alpha.convert("L").save(out, "PNG", optimize=True)   # nur die Maske zurück – das Foto hat die App ja
    del bild, alpha
    gc.collect()
    return out.getvalue()


@app.get("/status")
async def status():
    return {"ok": True, "version": VERSION, "wartend": WARTEND, "fertig_seit_start": FERTIG,
            "laeuft_seit_min": round((time.time() - GESTARTET) / 60)}


@app.post("/freistellen")
async def freistellen(foto: UploadFile = File(...), authorization: str | None = Header(None)):
    global WARTEND, FERTIG
    q = await _pruefen(authorization)
    daten = await foto.read(MAX_BYTES + 1)
    if len(daten) > MAX_BYTES:
        raise HTTPException(413, "Foto zu groß")
    if WARTEND >= 8:
        raise HTTPException(503, "Gerade viel los – bitte gleich nochmal")
    WARTEND += 1
    try:
        async with SPERRE:
            t = time.time()
            maske = await asyncio.to_thread(_freistellen, daten)
            dauer = round(time.time() - t, 1)
            FERTIG += 1
    finally:
        WARTEND -= 1
        del daten
    return Response(maske, media_type="image/png",
                    headers={"X-Dauer": str(dauer), "X-Heute": str(q.get("heute", "")), "X-Limit": str(q.get("limit", ""))})
